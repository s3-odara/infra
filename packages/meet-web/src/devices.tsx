import type { AudioCaptureOptions } from 'livekit-client';
import { createContext, type ComponentChildren } from 'preact';
import { useCallback, useContext, useEffect, useState } from 'preact/hooks';

export type AudioProcessingKey = 'echoCancellation' | 'noiseSuppression' | 'autoGainControl';
export type AudioProcessingState = Record<AudioProcessingKey, boolean>;

export const DEVICE_LABELS: Readonly<Record<MediaDeviceKind, string>> = {
  audioinput: 'マイク',
  videoinput: 'カメラ',
  audiooutput: 'スピーカー',
};

export const AUDIO_PROCESSING_OPTIONS: readonly (readonly [AudioProcessingKey, string])[] = [
  ['echoCancellation', 'エコー除去'],
  ['noiseSuppression', 'ノイズ抑制'],
  ['autoGainControl', '自動音量調整 (AGC)'],
];

export const DEVICE_KINDS: readonly MediaDeviceKind[] = ['audioinput', 'videoinput', 'audiooutput'];

export const supportsSpeakerSelection =
  typeof AudioContext !== 'undefined' && 'setSinkId' in AudioContext.prototype;

export function stopStream(stream: MediaStream | null): void {
  if (!stream) return;
  for (const track of stream.getTracks()) {
    track.stop();
  }
}

export function getAudioCaptureOptions(
  audioProcessing: AudioProcessingState,
  audioInputId: string,
): AudioCaptureOptions {
  return {
    ...audioProcessing,
    ...(audioInputId ? { deviceId: audioInputId } : {}),
  };
}

function useDevicesState() {
  const [devices, setDevices] = useState<Record<MediaDeviceKind, MediaDeviceInfo[]>>({
    audioinput: [],
    videoinput: [],
    audiooutput: [],
  });
  const [selected, setSelected] = useState<Record<MediaDeviceKind, string>>({
    audioinput: '',
    videoinput: '',
    audiooutput: '',
  });
  const [audioProcessing, setAudioProcessing] = useState<AudioProcessingState>({
    echoCancellation: true,
    noiseSuppression: true,
    autoGainControl: true,
  });
  const [speakerMuted, setSpeakerMuted] = useState(false);

  const refresh = useCallback(async () => {
    if (!navigator.mediaDevices?.enumerateDevices) return;
    try {
      const all = await navigator.mediaDevices.enumerateDevices();
      const nextDevices: Record<MediaDeviceKind, MediaDeviceInfo[]> = {
        audioinput: all.filter((d) => d.kind === 'audioinput'),
        videoinput: all.filter((d) => d.kind === 'videoinput'),
        audiooutput: supportsSpeakerSelection ? all.filter((d) => d.kind === 'audiooutput') : [],
      };
      setDevices(nextDevices);
      // Keep '' as system default; only reset if an explicitly selected device disappeared.
      setSelected((prev) => {
        let changed = false;
        const next = { ...prev };
        for (const kind of DEVICE_KINDS) {
          if (prev[kind] && !nextDevices[kind].some((d) => d.deviceId === prev[kind])) {
            next[kind] = '';
            changed = true;
          }
        }
        return changed ? next : prev;
      });
    } catch {
      // Ignore enumeration errors before permissions are granted.
    }
  }, []);

  const requestMicrophonePermission = useCallback(async (): Promise<boolean> => {
    if (!navigator.mediaDevices?.getUserMedia) return false;
    try {
      const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      stopStream(stream);
      await refresh();
      return true;
    } catch {
      await refresh();
      return false;
    }
  }, [refresh]);

  const acquireCameraStream = useCallback(
    async (camId: string): Promise<MediaStream> => {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: camId ? { deviceId: { exact: camId } } : true,
        audio: false,
      });
      void refresh();
      return stream;
    },
    [refresh],
  );

  const selectDevice = useCallback((kind: MediaDeviceKind, deviceId: string) => {
    setSelected((prev) => ({ ...prev, [kind]: deviceId }));
  }, []);

  const toggleAudioProcessing = useCallback((key: AudioProcessingKey) => {
    setAudioProcessing((prev) => ({ ...prev, [key]: !prev[key] }));
  }, []);

  useEffect(() => {
    const handler = () => void refresh();
    navigator.mediaDevices?.addEventListener?.('devicechange', handler);
    return () => navigator.mediaDevices?.removeEventListener?.('devicechange', handler);
  }, [refresh]);

  return {
    devices,
    selected,
    audioProcessing,
    speakerMuted,
    setSpeakerMuted,
    selectDevice,
    toggleAudioProcessing,
    refresh,
    requestMicrophonePermission,
    acquireCameraStream,
  };
}

export type DevicesApi = ReturnType<typeof useDevicesState>;

const DevicesContext = createContext<DevicesApi | null>(null);

export function DevicesProvider({ children }: { children: ComponentChildren }) {
  const api = useDevicesState();
  return <DevicesContext.Provider value={api}>{children}</DevicesContext.Provider>;
}

export function useDevices(): DevicesApi {
  const ctx = useContext(DevicesContext);
  if (!ctx) throw new Error('useDevices must be used within DevicesProvider');
  return ctx;
}
