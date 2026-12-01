import { useEffect, useRef, useState } from 'react';
import { AppState, Pressable, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';
import { AudioModule, setAudioModeAsync } from 'expo-audio';
import microphone from '@fugood/react-native-audio-pcm-stream';
import { SafeAreaProvider, SafeAreaView } from 'react-native-safe-area-context';
import { confirm, demoIntent, evaluate, initialBank, money, type Challenge, type Draft } from './bank';
import { classify, hasModel, importModel, transcribe, type Model } from './models';

type Message = { text: string; label: string };
function Button({ title, onPress, disabled = false, secondary = false }: { title: string; onPress: () => void; disabled?: boolean; secondary?: boolean }) {
  return <Pressable accessibilityRole="button" disabled={disabled} onPress={onPress}
    style={[styles.button, secondary && styles.secondary, disabled && styles.disabled]}>
    <Text style={styles.buttonText}>{title}</Text>
  </Pressable>;
}

function Screen() {
  const [bank, setBank] = useState(initialBank);
  const [messages, setMessages] = useState<Message[]>([]);
  const [input, setInput] = useState('');
  const [status, setStatus] = useState('');
  const [busy, setBusy] = useState(false);
  const [recording, setRecording] = useState(false);
  const [settings, setSettings] = useState(false);
  const [models, setModels] = useState(() => ({ qwen: hasModel('qwen'), whisper: hasModel('whisper') }));
  const [draft, setDraft] = useState<Draft>();
  const [challenge, setChallenge] = useState<Challenge>();
  const [code, setCode] = useState('');
  const lock = useRef(false);
  const capture = useRef<{ stop: () => void; chunks: string[] } | null>(null);
  const scroll = useRef<ScrollView>(null);

  function stopRecording() {
    const current = capture.current;
    capture.current = null;
    current?.stop();
    return current?.chunks;
  }

  useEffect(() => {
    const subscription = AppState.addEventListener('change', (state) => {
      if (state !== 'active' && stopRecording()) {
        setRecording(false);
        void setAudioModeAsync({ allowsRecording: false }).catch(() => undefined);
      }
    });
    return () => { subscription.remove(); stopRecording(); };
  }, []);

  async function run(label: string, operation: () => Promise<void>) {
    if (lock.current) return;
    lock.current = true;
    setBusy(true);
    setStatus(label);
    try {
      await operation();
      setStatus('');
    } catch (error) {
      setStatus(error instanceof Error ? error.message : String(error));
    } finally {
      lock.current = false;
      setBusy(false);
    }
  }

  function load(model: Model) {
    void run('Импортирую веса…', async () => {
      if (await importModel(model)) setModels((value) => ({ ...value, [model]: true }));
    });
  }

  function submit() {
    const query = input.trim();
    if (!query || capture.current || draft) return;
    void run(models.qwen ? 'Qwen обрабатывает запрос на телефоне…' : 'Выполняю демосценарий…', async () => {
      const op = models.qwen ? await classify(query) : demoIntent(query);
      const reply = evaluate(bank, op, query);
      setMessages((items) => [...items, { text: query, label: 'Вы' },
        { text: reply.text, label: models.qwen ? 'ChaCha · Qwen на устройстве' : 'ChaCha · встроенный сценарий' }]);
      setInput('');
      setDraft(reply.draft);
    });
  }

  function finishVoice() {
    const audio = stopRecording();
    if (!audio) return;
    setRecording(false);
    void run('Whisper распознаёт речь на телефоне…', async () => {
      await setAudioModeAsync({ allowsRecording: false });
      setInput((await transcribe(audio)).slice(0, 800));
    });
  }

  function toggleVoice() {
    if (capture.current) {
      finishVoice();
      return;
    }
    void run('Включаю микрофон…', async () => {
      const permission = await AudioModule.requestRecordingPermissionsAsync();
      if (!permission.granted) throw new Error('Разрешите ChaCha использовать микрофон в настройках телефона.');
      await setAudioModeAsync({ allowsRecording: true });
      await microphone.init({ sampleRate: 16000, channels: 1, bitsPerSample: 16, audioSource: 6 });
      const chunks: string[] = [];
      const listener = microphone.on('data', (data) => chunks.push(data));
      const timer = setTimeout(finishVoice, 15000);
      capture.current = { chunks, stop: () => {
        clearTimeout(timer);
        listener.remove();
        microphone.stop();
      } };
      try {
        microphone.start();
        setRecording(true);
      } catch (error) {
        stopRecording();
        throw error;
      }
    });
  }

  function closeDraft() {
    setDraft(undefined);
    setChallenge(undefined);
    setCode('');
    setStatus('');
  }

  function approve() {
    if (!draft || !challenge || lock.current) return;
    const approval = challenge;
    setChallenge(undefined);
    setCode('');
    try {
      setBank(confirm(bank, draft, approval, code, Date.now()));
      setMessages((items) => [...items, { label: 'ChaCha · подтверждение', text: 'Операция исполнена в симуляторе. Баланс обновлён.' }]);
      closeDraft();
    } catch (error) {
      setStatus(error instanceof Error ? error.message : String(error));
    }
  }

  return <SafeAreaView style={styles.screen}>
    <View style={styles.row}>
      <View><Text style={styles.title}>ChaCha</Text><Text style={styles.muted}>ООО «Вектор» · офлайн-симулятор</Text></View>
      <Button title={settings ? 'Чат' : 'Модели'} secondary disabled={busy || recording || !!draft} onPress={() => setSettings(!settings)} />
    </View>
    {settings ? <View style={styles.panel}>
      <Text style={styles.body}>Qwen {models.qwen ? 'загружена' : 'не подключена'}</Text>
      <Button title="Импортировать Qwen (.gguf)" disabled={busy} onPress={() => load('qwen')} />
      <Text style={styles.body}>Whisper {models.whisper ? 'загружена' : 'не подключена'}</Text>
      <Button title="Импортировать Whisper (.bin)" disabled={busy} onPress={() => load('whisper')} />
    </View> : <>
      <ScrollView ref={scroll} contentContainerStyle={styles.messages} keyboardShouldPersistTaps="handled"
        onContentSizeChange={() => scroll.current?.scrollToEnd({ animated: true })}>
        <View style={styles.panel}>
          <Text style={styles.body}>Основной счёт •• 8042</Text>
          <Text style={styles.title}>{money(bank.available)}</Text>
          <Text style={styles.muted}>Карта •• 4242 · {money(bank.cards['4242'])}</Text>
        </View>
        {messages.length === 0 && <Text style={styles.muted}>Например, «Покажи баланс» или «Переведи 150 BYN на бизнес-карту 4242».</Text>}
        {messages.map((item, index) => <View key={index} style={styles.panel}>
          <Text style={styles.muted}>{item.label}</Text><Text style={styles.body}>{item.text}</Text>
        </View>)}
        {draft && <View style={styles.panel}>
          <Text style={styles.body}>Подтверждение черновика</Text>
          <Text style={styles.body}>Счёт •• 8042 → {draft.kind === 'card' ? `карта •• ${draft.target}` : draft.target}</Text>
          <Text style={styles.body}>{money(draft.amount)} · {draft.purpose}</Text>
          {challenge && <>
            <Text style={styles.muted}>Тестовый SMS-код {challenge.code} · действует 2 минуты</Text>
            <TextInput accessibilityLabel="Тестовый SMS-код" style={styles.input} value={code} onChangeText={setCode} keyboardType="number-pad" maxLength={6} />
            <Button title="Подтвердить" disabled={code.length !== 6} onPress={approve} />
          </>}
          <Button title={challenge ? 'Запросить новый тестовый код' : 'Запросить тестовый SMS-код'} secondary onPress={() => {
            setChallenge({ code: String(Math.floor(100000 + Math.random() * 900000)), expires: Date.now() + 120000 });
            setCode('');
            setStatus('');
          }} />
          <Button title="Отменить" secondary onPress={closeDraft} />
        </View>}
      </ScrollView>
      <View style={styles.composer}>
        <TextInput accessibilityLabel="Команда для ChaCha" editable={!busy && !recording && !draft}
          style={styles.input} placeholder="Команда для ChaCha" placeholderTextColor="#8f91a8"
          value={input} onChangeText={setInput} maxLength={800} onSubmitEditing={submit} returnKeyType="send" />
        <View style={styles.row}>
          <Button title={recording ? 'Распознать' : 'Микрофон'} disabled={busy || !models.whisper || !!draft} secondary onPress={toggleVoice} />
          <Button title="Отправить" disabled={busy || recording || !input.trim() || !!draft} onPress={submit} />
        </View>
        {recording && <Text style={styles.muted}>Идёт запись · до 15 секунд</Text>}
      </View>
    </>}
    {!!status && <Text accessibilityLiveRegion="polite" style={styles.status}>{status}</Text>}
  </SafeAreaView>;
}

export default function App() {
  return <SafeAreaProvider><Screen /></SafeAreaProvider>;
}

const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#171824', paddingHorizontal: 16 },
  row: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', paddingVertical: 8, gap: 8 },
  title: { color: '#ffffff', fontWeight: '700', fontSize: 28 },
  muted: { color: '#bdc0d3', fontSize: 14 },
  body: { color: '#f0f0f8', fontSize: 16, lineHeight: 22 },
  status: { color: '#ffe1a0', paddingVertical: 6 },
  messages: { gap: 10, paddingVertical: 10 },
  panel: { borderRadius: 12, backgroundColor: '#252738', padding: 14, gap: 8 },
  composer: { paddingVertical: 8, gap: 4 },
  input: { padding: 12, minHeight: 48, borderRadius: 8, backgroundColor: '#252738', color: '#ffffff', fontSize: 16 },
  button: { minHeight: 44, paddingHorizontal: 12, paddingVertical: 10, borderRadius: 8, justifyContent: 'center', backgroundColor: '#6949bb' },
  secondary: { backgroundColor: '#34364e' },
  disabled: { opacity: 0.4 },
  buttonText: { color: '#ffffff', fontWeight: '600', textAlign: 'center' },
});
