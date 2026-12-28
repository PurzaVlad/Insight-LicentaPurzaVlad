import {ensureModel, MODEL, removeOtherModels} from '../src/api/model';

const mockFiles = new Map<string, number>();
const mockState = {freeSpace: 1e11, marker: null as string | null};
const mockDownload = jest.fn();

jest.mock('react-native-fs', () => ({
  DocumentDirectoryPath: '/docs',
  exists: async (path: string) => mockFiles.has(path),
  stat: async (path: string) => ({size: mockFiles.get(path)}),
  unlink: async (path: string) => void mockFiles.delete(path),
  getFSInfo: async () => ({freeSpace: mockState.freeSpace}),
  moveFile: async (from: string, to: string) => {
    mockFiles.set(to, mockFiles.get(from)!);
    mockFiles.delete(from);
  },
  readDir: async () =>
    [...mockFiles.keys()].map(path => ({
      path,
      name: path.split('/').pop(),
      isFile: () => true,
    })),
  downloadFile: (options: any) => mockDownload(options),
}));
jest.mock('@react-native-async-storage/async-storage', () => ({
  getItem: async () => mockState.marker,
  removeItem: async () => {
    mockState.marker = null;
  },
}));

const path = `/docs/${MODEL.filename}`;
const answer = (bytesWritten: number, statusCode = 200) => (options: any) => {
  mockFiles.set(options.toFile, bytesWritten);
  options.begin({jobId: 7, contentLength: MODEL.sizeBytes});
  options.progress({bytesWritten, contentLength: MODEL.sizeBytes});
  return {promise: Promise.resolve({statusCode, bytesWritten})};
};
const signal = () => ({cancelled: false, jobId: null});

beforeEach(() => {
  mockFiles.clear();
  mockState.freeSpace = 1e11;
  mockState.marker = null;
  mockDownload.mockReset();
});

test('a complete file is used as it is', async () => {
  mockFiles.set(path, MODEL.sizeBytes);
  await expect(ensureModel(jest.fn(), signal())).resolves.toBe(path);
  expect(mockDownload).not.toHaveBeenCalled();
});

test('a nearly complete file from an interrupted download is fetched again', async () => {
  mockFiles.set(path, Math.floor(MODEL.sizeBytes * 0.97));
  mockState.marker = 'in_progress';
  mockDownload.mockImplementation(answer(MODEL.sizeBytes));
  const progress = jest.fn();
  await ensureModel(progress, signal());
  expect(mockFiles.get(path)).toBe(MODEL.sizeBytes);
  expect(progress).toHaveBeenLastCalledWith(1);
  expect(mockState.marker).toBeNull();
});

test('a cut short download never reaches the final path', async () => {
  mockDownload.mockImplementation(answer(5e8));
  await expect(ensureModel(jest.fn(), signal())).rejects.toThrow('cut short');
  expect(mockDownload).toHaveBeenCalledTimes(2);
  expect(mockFiles.size).toBe(0);
});

test('a full phone is reported before downloading', async () => {
  mockState.freeSpace = 5e8;
  await expect(ensureModel(jest.fn(), signal())).rejects.toThrow(/Free up about 1\.1 GB/);
  expect(mockDownload).not.toHaveBeenCalled();
});

test('only other models are removed', async () => {
  mockFiles.set(path, 1).set('/docs/old.gguf', 1).set('/docs/notes.txt', 1);
  await removeOtherModels();
  expect([...mockFiles.keys()]).toEqual([path, '/docs/notes.txt']);
});
