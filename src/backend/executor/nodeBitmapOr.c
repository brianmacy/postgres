/*-------------------------------------------------------------------------
 *
 * nodeBitmapOr.c
 *	  routines to handle BitmapOr nodes.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/executor/nodeBitmapOr.c
 *
 *-------------------------------------------------------------------------
 */
/*
 * INTERFACE ROUTINES
 *		ExecInitBitmapOr	- initialize the BitmapOr node
 *		MultiExecBitmapOr	- retrieve the result bitmap from the node
 *		ExecEndBitmapOr		- shut down the BitmapOr node
 *		ExecReScanBitmapOr	- rescan the BitmapOr node
 *
 *	 NOTES
 *		BitmapOr nodes don't make use of their left and right
 *		subtrees, rather they maintain a list of subplans,
 *		much like Append nodes.  The logic is much simpler than
 *		Append, however, since we needn't cope with forward/backward
 *		execution.
 *
 *		Each BitmapIndexScan input usually starts with a descent of its
 *		index that ends in a read of a leaf page.  When those reads have to
 *		go to storage, running the inputs one after another means waiting
 *		for each read in turn.  So we ask the index AM to start reading the
 *		first pages of the inputs after the one we're about to run (see
 *		index_prefetch_first), up to a lookahead distance that adapts like a
 *		read stream's: it doubles whenever a read was started, and shrinks
 *		when every page was already in shared buffers, eventually turning
 *		prefetching off.  While it's off, each execution starts by trying
 *		just the second input, and turns prefetching on if that started a
 *		read.  With a cached index, that costs one descent of the index's
 *		upper levels per execution.  This state survives rescans, so a
 *		BitmapOr on the inner side of a nested loop prefetches from its
 *		first input on once it has found that reads are needed.  Pages read
 *		this way count towards the BitmapOr's buffer usage, not that of the
 *		input that uses them; that input's EXPLAIN shows the prefetch, and
 *		its I/O timing includes any wait for the read to complete.
 *
 *		Prefetching for an input sets up its scan keys, evaluating any
 *		runtime key expressions before the inputs ahead of it have run.
 *		That doesn't change the result, but if expressions in two inputs
 *		would raise errors, which error is reported can change.  As with
 *		other expressions (see "Expression Evaluation Rules" in the docs),
 *		the order in which the arms of an OR are evaluated isn't defined.
 */

#include "postgres.h"

#include "executor/executor.h"
#include "executor/instrument.h"
#include "executor/nodeBitmapIndexscan.h"
#include "executor/nodeBitmapOr.h"
#include "nodes/tidbitmap.h"
#include "miscadmin.h"
#include "storage/bufmgr.h"
#include "utils/rel.h"
#include "utils/spccache.h"

/*
 * Initial and maximum prefetch distance, in inputs.  Prefetching for an input
 * means a descent of its index's upper levels, done before we run the input
 * we're at, so don't get too far ahead.
 */
#define BITMAPOR_PREFETCH_INITIAL_DISTANCE	4
#define BITMAPOR_PREFETCH_MAX_DISTANCE		64


/* ----------------------------------------------------------------
 *		ExecBitmapOr
 *
 *		stub for pro forma compliance
 * ----------------------------------------------------------------
 */
static TupleTableSlot *
ExecBitmapOr(PlanState *pstate)
{
	elog(ERROR, "BitmapOr node does not support ExecProcNode call convention");
	return NULL;
}

/* ----------------------------------------------------------------
 *		ExecInitBitmapOr
 *
 *		Begin all of the subscans of the BitmapOr node.
 * ----------------------------------------------------------------
 */
BitmapOrState *
ExecInitBitmapOr(BitmapOr *node, EState *estate, int eflags)
{
	BitmapOrState *bitmaporstate = makeNode(BitmapOrState);
	PlanState **bitmapplanstates;
	int			nplans;
	int			i;
	ListCell   *l;
	Plan	   *initNode;

	/* check for unsupported flags */
	Assert(!(eflags & (EXEC_FLAG_BACKWARD | EXEC_FLAG_MARK)));

	/*
	 * Set up empty vector of subplan states
	 */
	nplans = list_length(node->bitmapplans);

	bitmapplanstates = palloc0_array(PlanState *, nplans);

	/*
	 * create new BitmapOrState for our BitmapOr node
	 */
	bitmaporstate->ps.plan = (Plan *) node;
	bitmaporstate->ps.state = estate;
	bitmaporstate->ps.ExecProcNode = ExecBitmapOr;
	bitmaporstate->bitmapplans = bitmapplanstates;
	bitmaporstate->nplans = nplans;

	/*
	 * call ExecInitNode on each of the plans to be executed and save the
	 * results into the array "bitmapplanstates".
	 */
	i = 0;
	foreach(l, node->bitmapplans)
	{
		initNode = (Plan *) lfirst(l);
		bitmapplanstates[i] = ExecInitNode(initNode, estate, eflags);
		i++;
	}

	/* We only prefetch for BitmapIndexScan inputs */
	bitmaporstate->pfskip = palloc_array(bool, nplans);
	for (i = 0; i < nplans; i++)
		bitmaporstate->pfskip[i] =
			!IsA(bitmapplanstates[i], BitmapIndexScanState);
	bitmaporstate->pfactive = false;
	bitmaporstate->pfdistance = 0;
	bitmaporstate->pfmaxdistance = -1;

	/*
	 * Miscellaneous initialization
	 *
	 * BitmapOr plans don't have expression contexts because they never call
	 * ExecQual or ExecProject.  They don't need any tuple slots either.
	 */

	return bitmaporstate;
}

/*
 * The maximum lookahead distance: the largest effective_io_concurrency of the
 * tablespaces of the indexes that we may prefetch for, but no more than
 * BITMAPOR_PREFETCH_MAX_DISTANCE.  Computed once, on first use.
 */
static int
BitmapOrMaxPrefetchDistance(BitmapOrState *node)
{
	if (node->pfmaxdistance < 0)
	{
		int			maxdistance = 0;

		for (int i = 0; i < node->nplans; i++)
		{
			BitmapIndexScanState *input;

			if (node->pfskip[i])
				continue;
			input = (BitmapIndexScanState *) node->bitmapplans[i];
			maxdistance = Max(maxdistance,
							  get_tablespace_io_concurrency(input->biss_RelationDesc->rd_rel->reltablespace));
		}
		node->pfmaxdistance = Min(maxdistance, BITMAPOR_PREFETCH_MAX_DISTANCE);
	}
	return node->pfmaxdistance;
}

/*
 * Start reading the first index pages of the inputs that follow 'current',
 * the input we're about to run, up to 'distance' inputs ahead.  '*pfnext' is
 * the first input that we haven't tried yet in this execution.  Returns the
 * number of inputs for which a read was started.
 */
static int
BitmapOrPrefetch(BitmapOrState *node, int current, int distance, int *pfnext)
{
	int			end = Min(node->nplans, current + 1 + distance);
	int			ntried = 0;
	int			nstarted = 0;
	int			i;

	for (i = Max(*pfnext, current + 1); i < end; i++)
	{
		IndexPrefetchResult result;

		if (node->pfskip[i])
			continue;

		result = ExecBitmapIndexScanPrefetch((BitmapIndexScanState *) node->bitmapplans[i]);
		if (result == INDEX_PREFETCH_UNSUPPORTED)
			node->pfskip[i] = true;
		else
		{
			ntried++;
			if (result == INDEX_PREFETCH_STARTED)
				nstarted++;
		}
	}
	*pfnext = Max(*pfnext, i);

	if (node->pfactive)
	{
		if (nstarted > 0)
			node->pfdistance = Min(node->pfdistance * 2,
								   BitmapOrMaxPrefetchDistance(node));
		else if (ntried > 0 && --node->pfdistance < 2)
			node->pfactive = false;
	}

	return nstarted;
}

/* ----------------------------------------------------------------
 *	   MultiExecBitmapOr
 * ----------------------------------------------------------------
 */
Node *
MultiExecBitmapOr(BitmapOrState *node)
{
	PlanState **bitmapplans;
	int			nplans;
	int			i;
	int			pfnext = 0;
	TIDBitmap  *result = NULL;

	/* must provide our own instrumentation support */
	if (node->ps.instrument)
		InstrStartNode(node->ps.instrument);

	/*
	 * get information from the node
	 */
	bitmapplans = node->bitmapplans;
	nplans = node->nplans;

	/*
	 * If we aren't prefetching, find out whether the inputs' index pages have
	 * to be read: try the second input.  Only bother if there's an input
	 * after that one to prefetch for.
	 */
	if (!node->pfactive && nplans > 2 && BitmapOrMaxPrefetchDistance(node) >= 2 &&
		BitmapOrPrefetch(node, 0, 1, &pfnext) > 0)
	{
		node->pfactive = true;
		node->pfdistance = Min(BITMAPOR_PREFETCH_INITIAL_DISTANCE,
							   BitmapOrMaxPrefetchDistance(node));
	}

	/*
	 * Scan all the subplans and OR their result bitmaps
	 */
	for (i = 0; i < nplans; i++)
	{
		PlanState  *subnode = bitmapplans[i];
		TIDBitmap  *subresult;

		if (node->pfactive)
			BitmapOrPrefetch(node, i, node->pfdistance, &pfnext);

		/*
		 * We can special-case BitmapIndexScan children to avoid an explicit
		 * tbm_union step for each child: just pass down the current result
		 * bitmap and let the child OR directly into it.
		 */
		if (IsA(subnode, BitmapIndexScanState))
		{
			if (result == NULL) /* first subplan */
			{
				/* XXX should we use less than work_mem for this? */
				result = tbm_create(work_mem * (Size) 1024,
									((BitmapOr *) node->ps.plan)->isshared ?
									node->ps.state->es_query_dsa : NULL);
			}

			((BitmapIndexScanState *) subnode)->biss_result = result;

			subresult = (TIDBitmap *) MultiExecProcNode(subnode);

			if (subresult != result)
				elog(ERROR, "unrecognized result from subplan");
		}
		else
		{
			/* standard implementation */
			subresult = (TIDBitmap *) MultiExecProcNode(subnode);

			if (!subresult || !IsA(subresult, TIDBitmap))
				elog(ERROR, "unrecognized result from subplan");

			if (result == NULL)
				result = subresult; /* first subplan */
			else
			{
				tbm_union(result, subresult);
				tbm_free(subresult);
			}
		}
	}

	/* We could return an empty result set here? */
	if (result == NULL)
		elog(ERROR, "BitmapOr doesn't support zero inputs");

	/* must provide our own instrumentation support */
	if (node->ps.instrument)
		InstrStopNode(node->ps.instrument, 0 /* XXX */ );

	return (Node *) result;
}

/* ----------------------------------------------------------------
 *		ExecEndBitmapOr
 *
 *		Shuts down the subscans of the BitmapOr node.
 *
 *		Returns nothing of interest.
 * ----------------------------------------------------------------
 */
void
ExecEndBitmapOr(BitmapOrState *node)
{
	PlanState **bitmapplans;
	int			nplans;
	int			i;

	/*
	 * get information from the node
	 */
	bitmapplans = node->bitmapplans;
	nplans = node->nplans;

	/*
	 * shut down each of the subscans (that we've initialized)
	 */
	for (i = 0; i < nplans; i++)
	{
		if (bitmapplans[i])
			ExecEndNode(bitmapplans[i]);
	}
}

void
ExecReScanBitmapOr(BitmapOrState *node)
{
	int			i;

	for (i = 0; i < node->nplans; i++)
	{
		PlanState  *subnode = node->bitmapplans[i];

		/*
		 * ExecReScan doesn't know about my subplans, so I have to do
		 * changed-parameter signaling myself.
		 */
		if (node->ps.chgParam != NULL)
			UpdateChangedParamSet(subnode, node->ps.chgParam);

		/*
		 * If chgParam of subnode is not null then plan will be re-scanned by
		 * first ExecProcNode.
		 */
		if (subnode->chgParam == NULL)
			ExecReScan(subnode);
	}
}
