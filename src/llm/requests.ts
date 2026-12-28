/**
 * Requests coming from Swift are plain strings with `<<<MARKER>>>` prefixes.
 * This file turns them into typed requests, and those into prompts + sampling params.
 */

export type RequestKind =
  | 'chat'
  | 'analysis'
  | 'title'
  | 'name'
  | 'summary'
  | 'tag'
  | 'keyword'
  | 'folderSplit'
  | 'subfolderRoute';

export type SummaryLength = 'short' | 'medium' | 'long';

export type ParsedRequest = {
  kind: RequestKind;
  content: string;
  nPredict: number | null;
  summaryLength: SummaryLength;
};

export type PromptMessage = {
  role: 'system' | 'user' | 'assistant';
  content: string;
};

export type CompletionRequest = {
  prompt: string;
  n_predict: number;
  temperature: number;
  top_p: number;
  min_p: number;
  penalty_repeat: number;
  stop: string[];
  json_schema?: string;
};

const DEFAULT_MAX_NEW_TOKENS = 250;

const KIND_MARKERS: Array<[string, RequestKind]> = [
  ['<<<ANALYSIS_REQUEST>>>', 'analysis'],
  ['<<<TITLE_REQUEST>>>', 'title'],
  ['<<<NAME_REQUEST>>>', 'name'],
  ['<<<TAG_REQUEST>>>', 'tag'],
  ['<<<KEYWORD_REQUEST>>>', 'keyword'],
  ['<<<FOLDER_SPLIT_REQUEST>>>', 'folderSplit'],
  ['<<<SUBFOLDER_ROUTE>>>', 'subfolderRoute'],
];

const TAG_SYSTEM_PROMPT = 'You label documents with short tags.';

// The question itself comes last, after the document (see AIService.swift). With the
// categories listed here instead, the model answered with one of them for every document.
const KEYWORD_SYSTEM_PROMPT = 'You sort documents into folders.';

const ANALYSIS_SYSTEM_PROMPT = `You prepare a user's message for a document search. Return JSON.

"rewritten_query": the message as a question that makes sense on its own. Replace words like "it", "he", "that" and "there" with the names from the conversation. If the message already makes sense on its own, copy it.
"intent", pick one:
- "smalltalk": greetings and thanks
- "challenge_dispute": the user says the last answer is wrong or doubts it, like "that's wrong" or "are you sure?"
- "followup_clarification": continues the conversation, like "and when?" or "why did he?"
- "new_topic": asks about something else
- "ask_doc_fact": any other question
"focus_terms": 2-6 names, numbers and key words to search for.
"soft_expansions": 1-4 other words for the same things.
"needs_previous_doc_bias": true when the message continues with the same document.

EXAMPLE
RECENT CONVERSATION:
user: What is the deposit for the Elm Road flat?
assistant: $900.

CURRENT QUERY:
when do I get it back?
{"rewritten_query": "When do I get the deposit for the Elm Road flat back?", "intent": "followup_clarification", "focus_terms": ["deposit", "Elm Road flat"], "soft_expansions": ["refund"], "needs_previous_doc_bias": true}

EXAMPLE
RECENT CONVERSATION:
user: What does the vet report say about Milo?
assistant: He needs a blood test.

CURRENT QUERY:
How much did the new laptop cost?
{"rewritten_query": "How much did the new laptop cost?", "intent": "new_topic", "focus_terms": ["laptop", "cost"], "soft_expansions": ["price"], "needs_previous_doc_bias": false}`;

const FOLDER_SPLIT_SYSTEM_PROMPT =
  'Group these documents into 2-4 thematic subfolders. Refer to documents by their number. Return ONLY valid JSON with no explanation: {"subfolders":[{"name":"...","docs":[1,2]}]}';

const SUBFOLDER_ROUTE_SYSTEM_PROMPT =
  'Reply with only the subfolder name, nothing else.';

const STOP_TOKENS = [
  '<|im_end|>',
  '<|im_start|>',
  '<|system|>',
  '<|assistant|>',
  '<|user|>',
  '</s>',
  '<|endoftext|>',
];

const shortString = {type: 'string', maxLength: 40};

/** Must stay in sync with `QueryAnalysis` in NativeChatView.swift. */
export const ANALYSIS_SCHEMA = {
  type: 'object',
  properties: {
    // First, so the intent is chosen with the full question in view.
    rewritten_query: {type: 'string', maxLength: 240},
    intent: {
      enum: [
        'ask_doc_fact',
        'followup_clarification',
        'challenge_dispute',
        'smalltalk',
        'new_topic',
      ],
    },
    focus_terms: {type: 'array', items: shortString, maxItems: 6},
    soft_expansions: {type: 'array', items: shortString, maxItems: 4},
    needs_previous_doc_bias: {type: 'boolean'},
  },
  required: [
    'rewritten_query',
    'intent',
    'focus_terms',
    'soft_expansions',
    'needs_previous_doc_bias',
  ],
  additionalProperties: false,
};

/** Must stay in sync with `FolderSplitJSON` in DocumentModels.swift. */
export const FOLDER_SPLIT_SCHEMA = {
  type: 'object',
  properties: {
    subfolders: {
      type: 'array',
      minItems: 2,
      maxItems: 4,
      items: {
        type: 'object',
        properties: {
          name: shortString,
          docs: {type: 'array', items: {type: 'integer'}},
        },
        required: ['name', 'docs'],
        additionalProperties: false,
      },
    },
  },
  required: ['subfolders'],
  additionalProperties: false,
};

export const parseRequest = (raw: string): ParsedRequest => {
  let text = raw;
  let kind: RequestKind = 'chat';
  let nPredict: number | null = null;
  let summaryLength: SummaryLength = 'medium';

  const nPredictMatch = text.match(/<<<N_PREDICT:(\d+)>>>\n?/);
  if (nPredictMatch) {
    nPredict = parseInt(nPredictMatch[1], 10);
    text = text.replace(nPredictMatch[0], '');
  }

  // Control markers only ever appear at the start, so document text that happens
  // to contain one is left alone.
  for (;;) {
    text = text.trimStart();
    const marker = text.match(/^<<<[A-Z_]+(?::\w+)?>>>/)?.[0];
    if (!marker) break;
    text = text.slice(marker.length);

    const summary = marker.match(/^<<<SUMMARY_TASK(?::(\w+))?>>>$/);
    if (summary) {
      kind = 'summary';
      if (summary[1] === 'short' || summary[1] === 'long') {
        summaryLength = summary[1];
      }
      continue;
    }
    const known = KIND_MARKERS.find(([m]) => m === marker);
    if (known) kind = known[1];
    // NO_HISTORY / CHAT_DETAIL / CHAT_BRIEF carry no extra behaviour: Swift
    // already embeds the conversation history it wants the model to see.
  }

  return {kind, content: text.trim(), nPredict, summaryLength};
};

/** Splits a `SYSTEM:\n...\n\nSECTION:\n...` prompt into system and user messages. */
export const splitSystemPrompt = (input: string): PromptMessage[] => {
  const trimmed = input.trim();
  const asUser: PromptMessage[] = [{role: 'user', content: trimmed}];
  if (!trimmed.startsWith('SYSTEM:')) return asUser;

  const body = trimmed.slice('SYSTEM:'.length).trimStart();
  const section = /\n{2,}([A-Z][A-Z_ ]{2,}):\s*\n/.exec(body);
  if (!section) return asUser;

  const system = body.slice(0, section.index).trim();
  const user = body.slice(section.index).trim();
  if (!system || !user) return asUser;
  return [
    {role: 'system', content: system},
    {role: 'user', content: user},
  ];
};

/** Matches the chat template of Bonsai 2 (and Qwen3) with thinking disabled. */
export const formatPrompt = (messages: PromptMessage[]): string =>
  messages
    .map(m => `<|im_start|>${m.role}\n${m.content.trim()}<|im_end|>\n`)
    .join('') + '<|im_start|>assistant\n<think>\n\n</think>\n\n';

export const buildCompletion = (request: ParsedRequest): CompletionRequest => {
  const {kind, content, nPredict} = request;
  const withSystem = (system: string): PromptMessage[] => [
    {role: 'system', content: system},
    {role: 'user', content},
  ];
  const make = (
    messages: PromptMessage[],
    maxTokens: number,
    overrides: Partial<CompletionRequest> = {},
  ): CompletionRequest => ({
    prompt: formatPrompt(messages),
    n_predict: maxTokens,
    temperature: 0.2,
    top_p: 0.9,
    min_p: 0.05,
    // Off: the model was compared and chosen without a repetition penalty.
    penalty_repeat: 1.0,
    stop: [...STOP_TOKENS],
    ...overrides,
  });
  const json = (schema: object): Partial<CompletionRequest> => ({
    json_schema: JSON.stringify(schema),
  });

  switch (kind) {
    case 'analysis':
      return make(withSystem(ANALYSIS_SYSTEM_PROMPT), nPredict ?? 220, {
        ...json(ANALYSIS_SCHEMA),
        temperature: 0,
      });
    case 'folderSplit':
      return make(
        withSystem(FOLDER_SPLIT_SYSTEM_PROMPT),
        nPredict ?? 400,
        json(FOLDER_SPLIT_SCHEMA),
      );
    case 'title':
      return make(splitSystemPrompt(content), nPredict ?? 24);
    case 'name':
      return make(splitSystemPrompt(content), nPredict ?? 50);
    case 'tag':
      return make(withSystem(TAG_SYSTEM_PROMPT), nPredict ?? 60);
    case 'keyword':
      // No '\n' stop: the model may open with a blank line.
      return make(withSystem(KEYWORD_SYSTEM_PROMPT), 20);
    case 'subfolderRoute':
      return make(withSystem(SUBFOLDER_ROUTE_SYSTEM_PROMPT), 15);
    case 'summary':
      return make(
        splitSystemPrompt(content),
        nPredict ?? DEFAULT_MAX_NEW_TOKENS,
        {stop: [...STOP_TOKENS, '```']},
      );
    case 'chat':
      return make(
        splitSystemPrompt(content),
        nPredict ?? DEFAULT_MAX_NEW_TOKENS,
        {temperature: 0.35},
      );
  }
};
