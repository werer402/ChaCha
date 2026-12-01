declare module '@fugood/react-native-audio-pcm-stream' {
  const microphone: {
    init(options: { sampleRate: number; channels: number; bitsPerSample: number; audioSource: number }): void | Promise<void>;
    start(): void;
    stop(): void;
    on(event: 'data', callback: (base64: string) => void): { remove(): void };
  };
  export default microphone;
}
