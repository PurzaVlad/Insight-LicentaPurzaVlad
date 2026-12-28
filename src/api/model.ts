import RNFS from 'react-native-fs';
import AsyncStorage from '@react-native-async-storage/async-storage';

export const MODEL = {
  filename: 'Ternary-Bonsai-2-4B-Q2_0.gguf',
  // A fixed revision, so the file behind the link always matches `sizeBytes`.
  url: 'https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-gguf/resolve/50ebba61be85e5be07e8083db468ace0fc1bac43/Ternary-Bonsai-2-4B-Q2_0.gguf',
  sizeBytes: 1212103520,
};

/** Set by versions that downloaded straight into the final path. */
const LEGACY_IN_PROGRESS_KEY = 'edgeai:model_download_state';
const DOWNLOAD_ATTEMPTS = 2;
/** Left free after the download, so iOS and the user's own documents still fit. */
const SPARE_BYTES = 300 * 1024 * 1024;

export const modelPath = (): string =>
  `${RNFS.DocumentDirectoryPath}/${MODEL.filename}`;

const removeIfPresent = async (path: string): Promise<void> => {
  if (await RNFS.exists(path)) await RNFS.unlink(path);
};

/**
 * New downloads only reach the final path once complete. A file left by an older
 * version is trusted if its size is right, or if no download was cut short.
 */
export const hasCompleteModel = async (): Promise<boolean> => {
  const path = modelPath();
  if (!(await RNFS.exists(path))) return false;
  const size = Number((await RNFS.stat(path)).size);
  if (size === MODEL.sizeBytes) return true;
  const interrupted = await AsyncStorage.getItem(LEGACY_IN_PROGRESS_KEY);
  return interrupted === null && size > MODEL.sizeBytes * 0.95;
};

const assertFreeSpace = async (): Promise<void> => {
  const {freeSpace} = await RNFS.getFSInfo();
  const missing = MODEL.sizeBytes + SPARE_BYTES - freeSpace;
  if (missing > 0) {
    const gigabytes = (Math.ceil(missing / 1e8) / 10).toFixed(1);
    throw new Error(
      `Not enough storage. Free up about ${gigabytes} GB and try again.`,
    );
  }
};

const downloadTo = async (
  path: string,
  onProgress: (fraction: number) => void,
  onStart: (jobId: number) => void,
): Promise<void> => {
  let expected = 0;
  let lastPercent = -1;
  const {promise} = RNFS.downloadFile({
    fromUrl: MODEL.url,
    toFile: path,
    progressInterval: 250,
    begin: ({jobId, contentLength}) => {
      expected = contentLength;
      onStart(jobId);
    },
    progress: ({bytesWritten, contentLength}) => {
      const percent = Math.floor((bytesWritten / contentLength) * 100);
      if (percent === lastPercent) return;
      lastPercent = percent;
      onProgress(percent / 100);
    },
  });
  const {statusCode, bytesWritten} = await promise;
  if (statusCode !== 200) {
    throw new Error(`The download server answered with code ${statusCode}.`);
  }
  if (bytesWritten < (expected > 0 ? expected : MODEL.sizeBytes)) {
    throw new Error('The download was cut short.');
  }
};

/** Makes sure the model file is on disk, downloading it if needed. */
export const ensureModel = async (
  onProgress: (fraction: number) => void,
  signal: {cancelled: boolean; jobId: number | null},
): Promise<string> => {
  const path = modelPath();
  if (await hasCompleteModel()) return path;

  const partial = `${path}.part`;
  await removeIfPresent(path);
  await removeIfPresent(partial);
  await assertFreeSpace();

  for (let attempt = 1; ; attempt++) {
    try {
      onProgress(0);
      await downloadTo(partial, onProgress, jobId => {
        signal.jobId = jobId;
      });
      await RNFS.moveFile(partial, path);
      await AsyncStorage.removeItem(LEGACY_IN_PROGRESS_KEY);
      return path;
    } catch (error) {
      await removeIfPresent(partial);
      if (signal.cancelled || attempt >= DOWNLOAD_ATTEMPTS) throw error;
    } finally {
      signal.jobId = null;
    }
  }
};

/** Frees the space of models from earlier versions. Call once the current one works. */
export const removeOtherModels = async (): Promise<void> => {
  const items = await RNFS.readDir(RNFS.DocumentDirectoryPath);
  for (const item of items) {
    if (item.isFile() && item.name.endsWith('.gguf') && item.name !== MODEL.filename) {
      await RNFS.unlink(item.path);
    }
  }
};
