/**
 * @format
 */

import React from 'react';
import {DeviceEventEmitter, NativeModules} from 'react-native';
import ReactTestRenderer from 'react-test-renderer';

type Pending = {params: any; finish: (result: any) => void};
const mockPending: Pending[] = [];
const mockContext = {
  completion: jest.fn(
    (params: any) => new Promise(resolve => mockPending.push({params, finish: resolve})),
  ),
  // Like llama.cpp: the running completion returns what it has so far.
  stopCompletion: jest.fn(async () => mockPending.shift()?.finish({text: 'partial'})),
};

jest.mock('../src/api/model', () => ({
  ensureModel: jest.fn(async () => '/docs/model.gguf'),
  hasCompleteModel: jest.fn(async () => true),
  modelPath: () => '/docs/model.gguf',
  removeOtherModels: jest.fn(async () => {}),
}));
jest.mock('react-native-fs', () => ({unlink: jest.fn(async () => {}), stopDownload: jest.fn()}));
jest.mock('llama.rn', () => ({
  initLlama: jest.fn(async () => mockContext),
  releaseAllLlama: jest.fn(async () => {}),
}));
jest.mock('../src/native/NativeChatView', () => () => null);

const edgeAI = {
  addListener: jest.fn(),
  removeListeners: jest.fn(),
  getModelConsentState: async () => ({consented: true, declined: false}),
  isMeteredConnection: jest.fn(async () => false),
  setModelReady: jest.fn(),
  setDownloadProgress: jest.fn(),
  setModelPhase: jest.fn(),
  excludeFromBackup: jest.fn(),
  resolveRequest: jest.fn(),
  rejectRequest: jest.fn(),
};
NativeModules.EdgeAI = edgeAI;

const flush = () =>
  ReactTestRenderer.act(async () => {
    for (let i = 0; i < 30; i++) await Promise.resolve();
  });
const send = async (requestId: string, prompt: string) => {
  DeviceEventEmitter.emit('EdgeAIRequest', {requestId, prompt});
  await flush();
};
const finish = async (text: string, extra = {}) => {
  mockPending.shift()!.finish({text, ...extra});
  await flush();
};

const SUMMARY = '<<<SUMMARY_TASK:medium>>><<<N_PREDICT:100>>>summarize';
let app: ReactTestRenderer.ReactTestRenderer;

beforeEach(async () => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  mockPending.length = 0;
  jest.clearAllMocks();
  const App = require('../App').default;
  await ReactTestRenderer.act(async () => {
    app = ReactTestRenderer.create(<App />);
  });
  await flush();
});
afterEach(() => ReactTestRenderer.act(() => app.unmount()));

test('keyword requests wait for a running summary', async () => {
  await send('s', SUMMARY);
  await send('k', '<<<KEYWORD_REQUEST>>>Title: Lease');
  expect(mockContext.stopCompletion).not.toHaveBeenCalled();
  await finish('- Rent is due monthly.');
  await finish('Legal');
  expect(edgeAI.resolveRequest.mock.calls).toEqual([
    ['s', '- Rent is due monthly.'],
    ['k', 'Legal'],
  ]);
});

test('chat interrupts a summary, which then runs again', async () => {
  await send('s', SUMMARY);
  await send('c', '<<<CHAT_DETAIL>>>When is rent due?');
  expect(mockContext.stopCompletion).toHaveBeenCalledTimes(1);
  await finish('Monthly.');
  expect(edgeAI.resolveRequest.mock.calls).toEqual([['c', 'Monthly.']]);
  await finish('- Rent is due monthly.');
  expect(edgeAI.resolveRequest).toHaveBeenLastCalledWith('s', '- Rent is due monthly.');
});

test('a cut off chat answer continues with its original prompt', async () => {
  await send('c', '<<<CHAT_DETAIL>>><<<N_PREDICT:10>>>Terms?');
  const first = mockPending[0].params.prompt;
  await finish('Rent is due', {stopped_limit: 1, tokens_evaluated: 50, tokens_predicted: 10});
  expect(mockPending[0].params.prompt).toBe(first + 'Rent is due');
  await finish(' monthly.', {tokens_predicted: 3});
  expect(edgeAI.resolveRequest).toHaveBeenCalledWith('c', 'Rent is due monthly.');
});

test('cancel stops the running chat and drops its answer', async () => {
  await send('c', '<<<CHAT_DETAIL>>>Terms?');
  DeviceEventEmitter.emit('EdgeAICancel', {});
  await flush();
  expect(edgeAI.rejectRequest.mock.calls).toEqual([['c', 'CANCELLED', 'CANCELLED']]);
  expect(edgeAI.resolveRequest).not.toHaveBeenCalled();
});

test('the model is announced as ready only once requests are listened for', () => {
  const requestListener = edgeAI.addListener.mock.calls.findIndex(([name]) => name === 'EdgeAIRequest');
  expect(requestListener).toBeGreaterThanOrEqual(0);
  expect(edgeAI.setModelReady.mock.invocationCallOrder[0]).toBeGreaterThan(
    edgeAI.addListener.mock.invocationCallOrder[requestListener],
  );
});

test('a failed download is reported and can be retried', async () => {
  await ReactTestRenderer.act(async () => app.unmount());
  const {ensureModel} = require('../src/api/model');
  jest.spyOn(console, 'error').mockImplementation(() => {});
  ensureModel.mockRejectedValueOnce(new Error('offline'));
  edgeAI.setModelReady.mockClear();
  const App = require('../App').default;
  await ReactTestRenderer.act(async () => {
    app = ReactTestRenderer.create(<App />);
  });
  await flush();
  expect(edgeAI.setModelPhase).toHaveBeenLastCalledWith('failed', 'offline');
  expect(edgeAI.setModelReady).not.toHaveBeenCalled();

  DeviceEventEmitter.emit('ModelConsentGranted', {});
  await flush();
  expect(edgeAI.setModelReady).toHaveBeenCalledWith(true);
});

test('a missing model waits for Wi-Fi on mobile data, unless asked for', async () => {
  await ReactTestRenderer.act(async () => app.unmount());
  const {ensureModel, hasCompleteModel} = require('../src/api/model');
  hasCompleteModel.mockResolvedValueOnce(false);
  edgeAI.isMeteredConnection.mockResolvedValueOnce(true);
  ensureModel.mockClear();
  const App = require('../App').default;
  await ReactTestRenderer.act(async () => {
    app = ReactTestRenderer.create(<App />);
  });
  await flush();
  expect(edgeAI.setModelPhase).toHaveBeenLastCalledWith('waitingForWiFi', '');
  expect(ensureModel).not.toHaveBeenCalled();

  DeviceEventEmitter.emit('ModelConsentGranted', {});
  await flush();
  expect(ensureModel).toHaveBeenCalled();
});
