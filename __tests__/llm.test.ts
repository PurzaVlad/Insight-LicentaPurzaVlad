import {
  dedupeSentences,
  postprocess,
  trimIncompleteTail,
} from '../src/llm/postprocess';
import {enqueue, Job, requeue, shouldPreempt} from '../src/llm/queue';
import {
  buildCompletion,
  parseRequest,
  RequestKind,
} from '../src/llm/requests';

const job = (kind: RequestKind, requestId: string = kind): Job => ({
  requestId,
  request: {kind, content: 'x', nPredict: null, summaryLength: 'medium'},
});
const ids = (queue: Job[]) => queue.map(j => j.requestId);

describe('parseRequest', () => {
  test.each([
    ['<<<NO_HISTORY>>><<<CHAT_DETAIL>>><<<N_PREDICT:220>>>SYSTEM:\nhi', 'chat', 220],
    ['<<<NO_HISTORY>>><<<NAME_REQUEST>>>Generate', 'name', null],
    ['<<<TAG_REQUEST>>>\n<<<N_PREDICT:50>>>\nList', 'tag', 50],
    ['<<<KEYWORD_REQUEST>>>\nTitle: x', 'keyword', null],
    ['<<<NO_HISTORY>>><<<ANALYSIS_REQUEST>>>\nSYSTEM:\nx', 'analysis', null],
    ['<<<TITLE_REQUEST>>>\nBased on', 'title', null],
    ['<<<FOLDER_SPLIT_REQUEST>>>\nFolder: x', 'folderSplit', null],
    ['<<<SUBFOLDER_ROUTE>>>\nParent: x', 'subfolderRoute', null],
  ])('%j', (raw, kind, nPredict) => {
    const parsed = parseRequest(raw);
    expect(parsed).toMatchObject({kind, nPredict});
    expect(parsed.content).not.toContain('<<<');
  });

  test('summary length', () => {
    const parsed = parseRequest(
      '<<<NO_HISTORY>>>\n<<<SUMMARY_TASK:long>>>\n<<<N_PREDICT:400>>>\nSYSTEM:\nWrite\n\nTITLE:\nLease',
    );
    expect(parsed).toMatchObject({kind: 'summary', summaryLength: 'long', nPredict: 400});
    expect(parsed.content.startsWith('SYSTEM:')).toBe(true);
  });

  test('markers inside document text do not change the task', () => {
    expect(parseRequest('<<<CHAT_DETAIL>>>Q\n<<<TAG_REQUEST>>>').kind).toBe('chat');
  });
});

describe('buildCompletion', () => {
  test('uses Qwen3 template and the parameter names llama.rn reads', () => {
    const params = buildCompletion(
      parseRequest('<<<CHAT_DETAIL>>>SYSTEM:\nBe brief.\n\nQUESTION:\nWhen?\n\nPASSAGES:\n[A]\nMay'),
    );
    expect(params.prompt).toBe(
      '<|im_start|>system\nBe brief.<|im_end|>\n' +
        '<|im_start|>user\nQUESTION:\nWhen?\n\nPASSAGES:\n[A]\nMay<|im_end|>\n' +
        '<|im_start|>assistant\n<think>\n\n</think>\n\n',
    );
    expect(params.penalty_repeat).toBe(1);
    expect(params).not.toHaveProperty('repeat_penalty');
  });

  test('structured tasks are constrained by a schema', () => {
    const params = buildCompletion(parseRequest('<<<ANALYSIS_REQUEST>>>SYSTEM:\na\n\nCURRENT QUERY:\nb'));
    expect(JSON.parse(params.json_schema!).required).toContain('rewritten_query');
    expect(params.penalty_repeat).toBe(1);
  });
});

describe('queue', () => {
  test('chat overtakes background work, equal priority stays in order', () => {
    const queue: Job[] = [];
    [job('keyword'), job('tag'), job('summary'), job('title'), job('analysis'), job('chat')].forEach(
      j => enqueue(queue, j),
    );
    expect(ids(queue)).toEqual(['analysis', 'chat', 'title', 'keyword', 'tag', 'summary']);
  });

  test('an interrupted summary resumes right after chat', () => {
    const queue = [job('chat'), job('tag')];
    requeue(queue, job('summary'));
    expect(ids(queue)).toEqual(['chat', 'summary', 'tag']);
  });

  test('only chat interrupts a summary', () => {
    expect(shouldPreempt(job('summary'), 'chat')).toBe(true);
    expect(shouldPreempt(job('summary'), 'keyword')).toBe(false);
    expect(shouldPreempt(job('tag'), 'chat')).toBe(false);
    expect(shouldPreempt(null, 'chat')).toBe(false);
  });
});

describe('postprocess', () => {
  const summary = parseRequest('<<<SUMMARY_TASK:medium>>><<<N_PREDICT:200>>>x');
  const chat = parseRequest('<<<CHAT_DETAIL>>>x');

  test('keeps bullets on their own lines', () => {
    const text = '- Rent is $1,250.50 per month.\n- Notice period is 45 days.';
    expect(postprocess(text, summary, false)).toBe(text);
    expect(postprocess(text, chat, false)).toBe(text);
  });

  test('keeps sentences that differ only by a number', () => {
    const text =
      'The revised invoice for the Northline account number 3181 totals 7,920 dollars overall.\n' +
      'The revised invoice for the Northline account number 3187 totals 7,020 dollars overall.';
    expect(dedupeSentences(text)).toBe(text);
  });

  test('drops repeated sentences and their bullets', () => {
    expect(
      dedupeSentences('- The lease ends in May.\n- The lease ends in May.\n- Pets are not allowed here.'),
    ).toBe('- The lease ends in May.\n- Pets are not allowed here.');
  });

  test('trims only what the token limit cut off', () => {
    expect(trimIncompleteTail('It costs $1,250.50 today. The rest is 3.')).toBe(
      'It costs $1,250.50 today. The rest is 3.',
    );
    expect(trimIncompleteTail('It costs $1,250.50 today. The oth')).toBe('It costs $1,250.50 today.');
    expect(trimIncompleteTail('- First point\n- Second point\n- Thi')).toBe('- First point\n- Second point');
    expect(trimIncompleteTail('1. First point.\n2. Sec')).toBe('1. First point.');
    expect(trimIncompleteTail('no boundary at all')).toBe('no boundary at all');
  });

  test('a finished answer without a final period is left alone', () => {
    expect(postprocess('$7,020', chat, false)).toBe('$7,020');
  });

  test('title and keyword', () => {
    expect(postprocess('Lease Notice Period\nExtra', parseRequest('<<<TITLE_REQUEST>>>x'), false)).toBe(
      'Lease Notice Period',
    );
    expect(postprocess('\nReal Estate, Legal', parseRequest('<<<KEYWORD_REQUEST>>>x'), false)).toBe('Real Estate');
  });
});
