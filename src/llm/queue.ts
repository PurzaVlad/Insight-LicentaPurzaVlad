import type {ParsedRequest, RequestKind} from './requests';

export type Job = {requestId: string; request: ParsedRequest};

/** Someone is looking at a spinner in chat. */
export const isInteractive = (kind: RequestKind): boolean =>
  kind === 'chat' || kind === 'analysis';

const priority = (kind: RequestKind): number => {
  if (isInteractive(kind)) return 0;
  if (kind === 'name' || kind === 'title') return 1;
  return 2;
};

/** Adds a job behind the ones of equal or higher priority. */
export const enqueue = (queue: Job[], job: Job): void => {
  const own = priority(job.request.kind);
  const index = queue.findIndex(j => priority(j.request.kind) > own);
  queue.splice(index < 0 ? queue.length : index, 0, job);
};

/** Puts an interrupted job back, ahead of the ones of equal priority. */
export const requeue = (queue: Job[], job: Job): void => {
  const own = priority(job.request.kind);
  const index = queue.findIndex(j => priority(j.request.kind) >= own);
  queue.splice(index < 0 ? queue.length : index, 0, job);
};

/** Only a running summary is long enough to be worth interrupting, and only for chat. */
export const shouldPreempt = (
  running: Job | null,
  incoming: RequestKind,
): boolean => running?.request.kind === 'summary' && isInteractive(incoming);
