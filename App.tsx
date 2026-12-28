import React, {useEffect, useRef, useState} from 'react';
import {StyleSheet, NativeModules, NativeEventEmitter} from 'react-native';
import RNFS from 'react-native-fs';
import {initLlama, releaseAllLlama} from 'llama.rn';
import {ensureModel, hasCompleteModel, modelPath, removeOtherModels} from './src/api/model';
import {postprocess} from './src/llm/postprocess';
import {
  enqueue,
  isInteractive,
  Job,
  requeue,
  shouldPreempt,
} from './src/llm/queue';
import {buildCompletion, parseRequest} from './src/llm/requests';

import NativeChatView from './src/native/NativeChatView';

if (!__DEV__) {
  console.log = () => {};
  console.warn = () => {};
  console.error = () => {};
}
const {EdgeAI} = NativeModules;

const LLAMA_INIT_PARAMS = {
  use_mlock: false,
  n_ctx: 3072,
  n_gpu_layers: -1, // Use all available GPU layers when supported
};
const CHAT_CONTINUATION_TOKENS = 80;

function App(): React.JSX.Element {
  const [context, setContext] = useState<any>(null);

  // Mirror of `context` state as a ref so processQueue always sees the latest value
  const contextRef = useRef<any>(null);
  // Guard against duplicate initialization
  const isInitializingRef = useRef(false);
  // Serialize AI requests to avoid "context is busy" errors
  const queueRef = useRef<Job[]>([]);
  const isRunningRef = useRef(false);
  const currentJobRef = useRef<Job | null>(null);
  const abortCurrentRef = useRef(false);
  const canceledRequestIdsRef = useRef<Set<string>>(new Set());

  useEffect(() => {
    const download = {cancelled: false, jobId: null as number | null};
    let openFailures = 0;

    const prepareModel = async () => {
      if (isInitializingRef.current) return;
      isInitializingRef.current = true;
      try {
        const path = await ensureModel(
          fraction => EdgeAI.setDownloadProgress(fraction),
          download,
        );
        EdgeAI.excludeFromBackup(path);
        if (download.cancelled) return;

        EdgeAI.setModelPhase('loading', '');
        // Consent can be given again while a context is still open.
        await releaseAllLlama();
        const llamaContext = await initLlama({
          model: path,
          ...LLAMA_INIT_PARAMS,
        }).catch(async err => {
          // Once can be low memory. Twice in a row means the file is damaged,
          // so the next "Try Again" downloads a fresh one.
          if (++openFailures >= 2) await RNFS.unlink(path);
          throw err;
        });
        if (download.cancelled) {
          await releaseAllLlama();
          return;
        }
        openFailures = 0;
        contextRef.current = llamaContext;
        setContext(llamaContext);
        removeOtherModels().catch(err =>
          console.warn('[Model] Could not remove old models:', err),
        );
      } catch (error: any) {
        if (download.cancelled) return;
        console.error('[Model] Setup failed:', error);
        EdgeAI.setModelPhase('failed', error?.message ?? String(error));
      } finally {
        isInitializingRef.current = false;
      }
    };

    // Sent after onboarding, and by every "Download" or "Try Again" button.
    const consentSub = new NativeEventEmitter(EdgeAI).addListener(
      'ModelConsentGranted',
      prepareModel,
    );
    EdgeAI.getModelConsentState()
      .then(async (state: {consented: boolean; declined: boolean}) => {
        if (!state.consented || state.declined) return;
        // An update can bring a new model. Don't spend mobile data on it unasked.
        if (!(await hasCompleteModel()) && (await EdgeAI.isMeteredConnection())) {
          if (!download.cancelled && !isInitializingRef.current) {
            EdgeAI.setModelPhase('waitingForWiFi', '');
          }
          return;
        }
        prepareModel();
      })
      .catch((err: any) => console.error('[Model] No consent state:', err));

    return () => {
      download.cancelled = true;
      consentSub.remove();
      if (download.jobId !== null) RNFS.stopDownload(download.jobId);
      releaseAllLlama().catch((err: any) =>
        console.warn('[Model] Release failed:', err),
      );
      EdgeAI.setModelPhase('off', '');
    };
  }, []);

  useEffect(() => {
    if (!context) return;

    const emitter = new NativeEventEmitter(EdgeAI);

    const generate = async (job: Job): Promise<string | null> => {
      const {requestId, request} = job;
      const ctx = contextRef.current;
      if (!ctx) throw new Error('Model context is not initialized');

      const params = buildCompletion(request);
      const wasInterrupted = () =>
        abortCurrentRef.current || canceledRequestIdsRef.current.has(requestId);
      const hitLimit = (result: any, limit: number): boolean =>
        !!result?.stopped_limit || Number(result?.tokens_predicted) >= limit;

      const startedAt = Date.now();
      // No token callback: it would send every token across JSI for nothing.
      const result = await ctx.completion(params);
      if (wasInterrupted()) return null;
      console.log('[EdgeAI]', request.kind, 'took', Date.now() - startedAt, 'ms', result?.timings);

      let text: string = result?.text ?? '';
      let truncated = hitLimit(result, params.n_predict);

      const usedTokens = Number(result?.tokens_evaluated) + Number(result?.tokens_predicted);
      const hasRoom = usedTokens + CHAT_CONTINUATION_TOKENS < LLAMA_INIT_PARAMS.n_ctx;
      if (request.kind === 'chat' && truncated && hasRoom) {
        // Resume from the same prompt, so the model still sees the passages and
        // llama.cpp reuses everything it has already evaluated.
        const more = await ctx.completion({
          ...params,
          prompt: params.prompt + text,
          n_predict: CHAT_CONTINUATION_TOKENS,
        });
        if (wasInterrupted()) return null;
        text += more?.text ?? '';
        truncated = hitLimit(more, CHAT_CONTINUATION_TOKENS);
      }

      const output = postprocess(text, request, truncated);
      return output || (request.kind === 'chat' ? '(No output)' : '');
    };

    const reinitializeModel = async () => {
      try {
        await releaseAllLlama();
        const newContext = await initLlama({
          model: modelPath(),
          ...LLAMA_INIT_PARAMS,
        });
        contextRef.current = newContext;
        setContext(newContext);
      } catch (err) {
        console.error('[EdgeAI] Reinitialization failed:', err);
        contextRef.current = null;
        setContext(null);
        queueRef.current
          .splice(0)
          .forEach(job => EdgeAI.rejectRequest(job.requestId, 'MODEL_NOT_READY', 'The AI model stopped working.'));
        EdgeAI.setModelPhase('failed', 'The AI model stopped working.');
      }
    };

    const runJob = async (job: Job) => {
      const {requestId} = job;
      currentJobRef.current = job;
      abortCurrentRef.current = false;
      try {
        const text = await generate(job);
        if (text !== null) EdgeAI.resolveRequest(requestId, text);
      } catch (e: any) {
        const message = e?.message ?? 'Unknown error';
        console.error('[EdgeAI] Generation error:', message);
        if (/context not found|context is full/i.test(message)) {
          abortCurrentRef.current = false;
          await reinitializeModel();
          EdgeAI.rejectRequest(requestId, 'CTX_RESET', 'The AI context was reset. Please try again.');
        } else if (!abortCurrentRef.current) {
          EdgeAI.rejectRequest(requestId, 'GEN_ERR', message);
        }
      } finally {
        // An interrupted summary still owes Swift an answer: run it again after chat.
        if (abortCurrentRef.current) requeue(queueRef.current, job);
        abortCurrentRef.current = false;
        canceledRequestIdsRef.current.delete(requestId);
        currentJobRef.current = null;
      }
    };

    const processQueue = async () => {
      if (isRunningRef.current) return;
      isRunningRef.current = true;
      try {
        for (let job = queueRef.current.shift(); job; job = queueRef.current.shift()) {
          await runJob(job);
        }
      } finally {
        isRunningRef.current = false;
      }
    };

    const stopCurrentCompletion = () => {
      contextRef.current?.stopCompletion()?.catch((err: any) => {
        console.warn('[EdgeAI] stopCompletion failed:', err);
      });
    };

    const requestSub = emitter.addListener('EdgeAIRequest', ({requestId, prompt}) => {
      if (!requestId || !prompt) {
        console.error('[EdgeAI] Invalid request - missing requestId or prompt');
        return;
      }
      const request = parseRequest(String(prompt));
      enqueue(queueRef.current, {requestId, request});
      if (shouldPreempt(currentJobRef.current, request.kind)) {
        abortCurrentRef.current = true;
        stopCurrentCompletion();
      }
      processQueue();
    });

    const cancelSub = emitter.addListener('EdgeAICancel', () => {
      const waiting = queueRef.current.filter(job => isInteractive(job.request.kind));
      queueRef.current = queueRef.current.filter(job => !isInteractive(job.request.kind));
      waiting.forEach(job => EdgeAI.rejectRequest(job.requestId, 'CANCELLED', 'CANCELLED'));

      const current = currentJobRef.current;
      if (current && isInteractive(current.request.kind)) {
        canceledRequestIdsRef.current.add(current.requestId);
        stopCurrentCompletion();
        EdgeAI.rejectRequest(current.requestId, 'CANCELLED', 'CANCELLED');
      }
    });

    // Only now: a request sent before the listener above exists would never be answered.
    EdgeAI.setModelReady(true);

    return () => {
      requestSub.remove();
      cancelSub.remove();
    };
  }, [context]);

  // Render native SwiftUI chat UI
  return <NativeChatView style={styles.container} />;
}

const styles = StyleSheet.create({
  container: {flex: 1},
});



export default App;
