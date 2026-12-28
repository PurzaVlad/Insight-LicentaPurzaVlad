import type {ParsedRequest} from './requests';

const PREAMBLE_LINE =
  /^\s*(Here(?:\s+(?:is|are|follows))?|Sure[,!]?|I will|I'll|I can|The user|As requested[,:]?|This is a summary|Below[:\s])[^\n]*\n/i;

const KEYWORD_PREAMBLE =
  /^\s*(Sure[,!]?|Here(?:\s+(?:is|are|follows))?|I will|I'll|I can|As requested[,:]?|Below[:\s])[^\n]*?[.!?:]\s*/i;

export const stripModelArtifacts = (input: string): string => {
  let text = input
    .replace(/<think>[\s\S]*?<\/think>/g, '')
    .replace(/<think>[\s\S]*/g, '');
  const template = text.search(/<\|[^|>\n]*\|>|<\/s>/);
  if (template >= 0) text = text.slice(0, template);
  return text.trim();
};

const squashStutter = (input: string): string =>
  input
    .replace(/\b([a-z]\w*)\b(?:[ \t]+\1\b){2,}/gi, '$1')
    .replace(/\b([a-z]\w*[ \t]+\w+)\b(?:[ \t]+\1\b){2,}/gi, '$1')
    .replace(/\b([a-z]\w*(?:[ \t]+\w+){0,4})\b(?:[ \t]*,[ \t]*\1\b){2,}/gi, '$1');

const STOPWORDS = new Set(
  (
    'a an the and or but if then else when while of to in on for with at by from as is are was were ' +
    'be been being it this that these those its their they them we you your i me my our ours'
  ).split(' '),
);

const contentWords = (sentence: string): Set<string> =>
  new Set(
    sentence
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s]/gu, ' ')
      .split(/\s+/)
      .filter(w => w && !STOPWORDS.has(w)),
  );

const isRepeat = (a: Set<string>, b: Set<string>): boolean => {
  let shared = 0;
  for (const word of a) {
    if (b.has(word)) shared++;
    // Same sentence about another amount, date or ID is new information.
    else if (/\d/.test(word)) return false;
  }
  for (const word of b) {
    if (/\d/.test(word) && !a.has(word)) return false;
  }
  return shared / (a.size + b.size - shared) >= 0.85;
};

/** Drops repeated sentences while keeping line breaks, bullets and headings. */
export const dedupeSentences = (input: string): string => {
  const seen: Array<Set<string>> = [];
  const lines: string[] = [];
  for (const line of input.split('\n')) {
    if (!line.trim()) {
      if (lines.length > 0 && lines[lines.length - 1] !== '') lines.push('');
      continue;
    }
    const kept = line.split(/(?<=[.!?])[ \t]+/).filter(sentence => {
      const words = contentWords(sentence);
      // Too short to call a repeat: list numbers, "Yes.", headings.
      if (words.size < 3) return true;
      if (seen.some(other => isRepeat(words, other))) return false;
      seen.push(words);
      return true;
    });
    const rebuilt = kept.join(' ');
    // Skip a line whose text was all repeats, along with its bullet or number.
    if (/^\s*(?:\d+[.)]|[-*•])?\s*$/.test(rebuilt)) continue;
    lines.push(rebuilt);
  }
  return lines.join('\n').trim();
};

/** Cuts text that ran into the token limit back to its last finished sentence or line. */
export const trimIncompleteTail = (input: string): string => {
  const text = input.trim();
  let end = text.lastIndexOf('\n');
  for (const match of text.matchAll(/[.!?]["')\]”*]*(?=\s|$)/g)) {
    end = Math.max(end, (match.index ?? 0) + match[0].length);
  }
  if (end <= 0) return text;
  const trimmed = text
    .slice(0, end)
    .replace(/\n\s*(?:\d+[.)]|[-*•]|#{1,6}[^\n]*)\s*$/, '')
    .trim();
  return trimmed || text;
};

const markdownToPlainText = (input: string): string =>
  input
    .replace(
      /^\s*(?:#{1,6}\s+.*|\*\*[^*\n]+:\*\*|\d+\.\s+\*\*[^*\n]+:\*\*|Key Points?:|Key Takeaways?:|Summary:|Overview:)\s*$/gim,
      '',
    )
    .replace(/^\s*(?:\d+\.|[•\-*])\s+/gm, '')
    .replace(/\*{1,3}([^*\n]+)\*{1,3}/g, '$1')
    .split('\n')
    .map(line => line.trim())
    .filter(Boolean)
    .join(' ');

const cleanSummary = (input: string, request: ParsedRequest): string => {
  let text =
    request.summaryLength === 'short' ? markdownToPlainText(input) : input;
  // "Here is a summary of the lease:" and friends, first line only.
  text = text.replace(/^\s*[^:\n]*\bsummary\b[^:\n]*:\s*/i, '');
  text = text.replace(PREAMBLE_LINE, '');
  text = dedupeSentences(squashStutter(text));
  if (request.nPredict !== null) {
    const budget = request.nPredict * 7;
    if (text.length > budget) text = trimIncompleteTail(text.slice(0, budget));
  }
  return text;
};

const cleanKeyword = (input: string): string => {
  const lines = input
    .split('\n')
    .map(line => line.trim())
    .filter(Boolean);
  const keyword =
    (lines[0] ?? '').replace(KEYWORD_PREAMBLE, '').trim() || (lines[1] ?? '');
  return keyword
    .split(/[,.]/)[0]
    .trim()
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 3)
    .join(' ');
};

const firstLine = (input: string): string => input.split('\n')[0].trim();

export const postprocess = (
  raw: string,
  request: ParsedRequest,
  hitTokenLimit: boolean,
): string => {
  const text = stripModelArtifacts(raw);
  switch (request.kind) {
    case 'analysis':
    case 'folderSplit':
      return text;
    case 'title':
    case 'subfolderRoute':
      return firstLine(text);
    case 'keyword':
      return cleanKeyword(text);
    case 'name':
    case 'tag':
      return squashStutter(text);
    case 'summary':
      return cleanSummary(
        hitTokenLimit ? trimIncompleteTail(text) : text,
        request,
      );
    case 'chat':
      return dedupeSentences(
        squashStutter(hitTokenLimit ? trimIncompleteTail(text) : text),
      );
  }
};
