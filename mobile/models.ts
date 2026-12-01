import { Buffer } from 'buffer';
import * as DocumentPicker from 'expo-document-picker';
import { File, Paths } from 'expo-file-system';
import { initLlama } from 'llama.rn';
import { initWhisper } from 'whisper.rn/index';
import { operations, type Operation } from './bank';
import { systemPrompt } from './prompt';

export type Model = 'qwen' | 'whisper';
const formats = { qwen: { name: 'qwen.gguf', suffix: '.gguf', magic: 'GGUF' }, whisper: { name: 'whisper.bin', suffix: '.bin', magic: 'lmgg' } };
const modelFile = (model: Model) => new File(Paths.document, formats[model].name);
export const hasModel = (model: Model) => modelFile(model).exists;

export async function importModel(model: Model) {
  const result = await DocumentPicker.getDocumentAsync({ copyToCacheDirectory: true });
  if (result.canceled) return false;
  const asset = result.assets[0];
  const picked = new File(asset.uri);
  const format = formats[model];
  try {
    if (!asset.name.toLowerCase().endsWith(format.suffix)) throw new Error(`Выберите файл ${format.suffix}.`);
    const handle = picked.open();
    try {
      if (Buffer.from(handle.readBytes(4)).toString('ascii') !== format.magic) throw new Error('В загруженном файле неверный формат весов.');
    } finally { handle.close(); }
    const current = modelFile(model);
    const backup = new File(Paths.document, `${format.name}.backup`);
    if (!current.exists && backup.exists) backup.move(current);
    if (backup.exists) backup.delete();
    if (current.exists) current.move(backup);
    try {
      picked.move(modelFile(model));
    } catch (error) {
      if (backup.exists && !modelFile(model).exists) backup.move(modelFile(model));
      throw error;
    }
    const old = new File(Paths.document, `${format.name}.backup`);
    if (old.exists) old.delete();
    return true;
  } finally {
    const cache = new File(asset.uri);
    if (cache.exists) cache.delete();
  }
}

const stringField = { type: 'string' };
const schema = {
  type: 'object', additionalProperties: false, required: ['Op', 'Target', 'Account', 'Amount', 'Purpose'],
  properties: { Op: { type: 'string', enum: operations }, Target: stringField, Account: stringField, Amount: stringField, Purpose: stringField },
};

export async function classify(query: string): Promise<Operation> {
  const model = await initLlama({ model: modelFile('qwen').uri, n_ctx: 2048, n_threads: 4, n_gpu_layers: 0 });
  try {
    const safeQuery = query.replaceAll('<|', '< |').replaceAll('|>', '| >');
    const result = await model.completion({
      prompt: `<|im_start|>system\n${systemPrompt}<|im_end|>\n<|im_start|>user\n${safeQuery}<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n`,
      n_predict: 160, temperature: 0, stop: ['<|im_end|>', '<|endoftext|>'],
      response_format: { type: 'json_schema', json_schema: { schema } },
    });
    const op = JSON.parse(result.text.trim()).Op;
    if (!operations.includes(op)) throw new Error('Qwen вернул некорректную команду.');
    return op;
  } finally { await model.release(); }
}

export async function transcribe(chunks: string[]) {
  const pcm = Buffer.concat(chunks.map((chunk) => Buffer.from(chunk, 'base64')));
  if (pcm.length < 6400) throw new Error('Запись слишком короткая. Повторите команду.');
  const samples = new Float32Array(Math.floor(pcm.length / 2));
  for (let i = 0; i < samples.length; i++) samples[i] = pcm.readInt16LE(i * 2) / 32768;
  const model = await initWhisper({ filePath: modelFile('whisper').uri, useGpu: false });
  try {
    const { promise } = model.transcribeData(samples.buffer, { language: 'ru', maxThreads: 4 });
    const text = (await promise).result.trim();
    if (!text) throw new Error('Whisper не распознал речь. Повторите команду.');
    return text;
  } finally { await model.release(); }
}
