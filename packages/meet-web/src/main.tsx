import { isE2EESupported } from 'livekit-client';
import { render } from 'preact';
import { useCallback, useEffect, useRef, useState } from 'preact/hooks';
import { CallView, connectLiveKitRoom, type ConnectedRoom } from './call';
import { MediaControlButtons } from './components';
import { DevicesProvider, stopStream, useDevices } from './devices';

interface Route {
  readonly roomId: string;
  readonly passphrase: string;
}

interface JoinRequest {
  displayName: string;
  micEnabled: boolean;
  camEnabled: boolean;
}

type AppPhase =
  | {
      readonly kind: 'status';
      readonly title: string;
      readonly message: string;
      readonly retryLabel?: string;
    }
  | {
      readonly kind: 'prejoin';
      readonly route: Route;
      readonly roomName: string;
    }
  | {
      readonly kind: 'call';
      readonly roomName: string;
      readonly connected: ConnectedRoom;
    };

function parseRoute(): { roomId: string | null; passphrase: string } {
  const match = /^\/r\/([A-Za-z0-9_-]{16,64})\/?$/.exec(window.location.pathname);
  return {
    roomId: match?.[1] ?? null,
    passphrase: window.location.hash ? window.location.hash.slice(1) : '',
  };
}

function App() {
  const devices = useDevices();
  const [phase, setPhase] = useState<AppPhase>({
    kind: 'status',
    title: '確認中...',
    message: '通話ルームを確認しています。',
  });

  const showStatus = useCallback((title: string, message: string, retryLabel?: string) => {
    setPhase({ kind: 'status', title, message, retryLabel });
  }, []);

  const loadRoom = useCallback(async () => {
    const { roomId, passphrase } = parseRoute();
    if (!roomId) {
      showStatus('Odarah Meet', '招待リンクから通話に参加してください。');
      return;
    }
    if (!passphrase) {
      showStatus(
        '暗号化鍵が見つかりません',
        '招待リンクの # 以降（暗号化鍵）が欠けています。完全なリンクから開き直してください。',
      );
      return;
    }
    if (!isE2EESupported()) {
      showStatus(
        '非対応のブラウザです',
        'このブラウザはエンドツーエンド暗号化（E2EE）に対応していないため通話に参加できません。',
      );
      return;
    }

    showStatus('確認中...', '通話ルームを確認しています。');
    try {
      const res = await fetch(`/api/rooms/${encodeURIComponent(roomId)}`, { cache: 'no-store' });
      if (!res.ok) {
        showStatus('通話が見つかりません', 'この通話リンクは無効か、すでに閉鎖されています。', '再確認');
        return;
      }
      const data = (await res.json()) as { name?: string };
      const roomName = data.name || '通話';
      document.title = `${roomName} - Odarah Meet`;
      setPhase({ kind: 'prejoin', route: { roomId, passphrase }, roomName });
    } catch {
      showStatus('接続エラー', 'サーバーと通信できませんでした。', '再確認');
    }
  }, [showStatus]);

  useEffect(() => {
    void loadRoom();
  }, [loadRoom]);

  const joinRoom = async (
    route: Route,
    fallbackRoomName: string,
    { displayName, micEnabled, camEnabled }: JoinRequest,
  ) => {
    const connected = await connectLiveKitRoom({
      roomId: route.roomId,
      passphrase: route.passphrase,
      displayName,
      micEnabled,
      camEnabled,
      devices,
    });
    const resolvedName = connected.roomName || fallbackRoomName;
    document.title = `${resolvedName} - Odarah Meet`;
    sessionStorage.setItem('meet_display_name', displayName);
    setPhase({ kind: 'call', roomName: resolvedName, connected });
    await devices.refresh();
  };

  const handleDisconnected = useCallback(() => {
    devices.setSpeakerMuted(false);
    showStatus('通話から退出しました', '', '再参加');
  }, [devices.setSpeakerMuted, showStatus]);

  return (
    <main class={`app${phase.kind === 'call' ? ' in-call' : ''}`}>
      {phase.kind === 'status' && (
        <section class="card status-card">
          <h1>{phase.title}</h1>
          {phase.message && <p class="muted">{phase.message}</p>}
          {phase.retryLabel && (
            <div class="actions">
              <button type="button" class="btn btn-primary" onClick={() => void loadRoom()}>
                {phase.retryLabel}
              </button>
            </div>
          )}
        </section>
      )}

      {phase.kind === 'prejoin' && (
        <PrejoinView
          roomName={phase.roomName}
          onJoin={(req) => joinRoom(phase.route, phase.roomName, req)}
        />
      )}

      {phase.kind === 'call' && (
        <CallView
          connected={phase.connected}
          roomName={phase.roomName}
          onDisconnected={handleDisconnected}
        />
      )}
    </main>
  );
}

function PrejoinView({
  roomName,
  onJoin,
}: {
  roomName: string;
  onJoin: (req: JoinRequest) => Promise<void>;
}) {
  const devices = useDevices();
  const [displayName, setDisplayName] = useState(
    () => sessionStorage.getItem('meet_display_name') ?? '',
  );
  const [micEnabled, setMicEnabled] = useState(true);
  const [camEnabled, setCamEnabled] = useState(false);
  const [joining, setJoining] = useState(false);
  const [error, setError] = useState('');
  const [hasPreview, setHasPreview] = useState(false);
  const videoRef = useRef<HTMLVideoElement>(null);
  const streamRef = useRef<MediaStream | null>(null);

  const releasePreview = () => {
    stopStream(streamRef.current);
    streamRef.current = null;
    if (videoRef.current) videoRef.current.srcObject = null;
    setHasPreview(false);
  };

  useEffect(() => {
    let active = true;
    void devices.requestPermission('audioinput').then((granted) => {
      if (!active || granted) return;
      setMicEnabled(false);
      setError('マイクの権限が許可されなかったためオフにしました。');
    });
    return () => {
      active = false;
    };
  }, [devices.requestPermission]);

  useEffect(() => {
    if (!camEnabled || joining || !navigator.mediaDevices?.getUserMedia) return;
    let cancelled = false;

    devices
      .acquireCameraStream(devices.selected.videoinput)
      .then((s) => {
        if (cancelled) {
          stopStream(s);
          return;
        }
        streamRef.current = s;
        if (videoRef.current) videoRef.current.srcObject = s;
        setHasPreview(true);
      })
      .catch(() => {
        if (!cancelled) {
          setCamEnabled(false);
          setError('カメラの起動に失敗しました。権限を確認してください。');
        }
      });

    return () => {
      cancelled = true;
      releasePreview();
    };
  }, [camEnabled, joining, devices.selected.videoinput, devices.acquireCameraStream]);

  const toggleMic = async () => {
    setError('');
    if (micEnabled) {
      setMicEnabled(false);
      return;
    }
    const granted = await devices.requestPermission('audioinput');
    if (granted) {
      setMicEnabled(true);
    } else {
      setError('マイクの起動に失敗しました。権限を確認してください。');
    }
  };

  const handleSubmit = async (e: Event) => {
    e.preventDefault();
    if (joining) return;
    const trimmed = displayName.trim();
    if (!trimmed) {
      setError('表示名を入力してください。');
      return;
    }
    setError('');
    releasePreview();
    setJoining(true);
    try {
      await onJoin({ displayName: trimmed, micEnabled, camEnabled });
    } catch (err) {
      setError(err instanceof Error ? err.message : '接続に失敗しました。');
      setJoining(false);
    }
  };

  return (
    <section class="card">
      <header class="prejoin-header">
        <h1>{roomName}</h1>
      </header>

      <div class="preview-box">
        <video ref={videoRef} autoplay playsInline muted />
        {!hasPreview && <div class="preview-placeholder">カメラはオフです</div>}
        <div class="preview-controls">
          <MediaControlButtons
            micOn={micEnabled}
            camOn={camEnabled}
            speakerMuted={devices.speakerMuted}
            disabled={joining}
            onToggleMic={() => void toggleMic()}
            onToggleCam={() => {
              setError('');
              setCamEnabled((c) => !c);
            }}
            onToggleSpeaker={() => devices.setSpeakerMuted((m) => !m)}
          />
        </div>
      </div>

      <form class="prejoin-form" onSubmit={(e) => void handleSubmit(e)}>
        <label class="field">
          <span>表示名</span>
          <input
            type="text"
            maxLength={64}
            required
            autoComplete="nickname"
            enterKeyHint="go"
            placeholder="名前を入力"
            disabled={joining}
            value={displayName}
            onInput={(e) => setDisplayName(e.currentTarget.value)}
          />
        </label>

        {error && <p class="error-text">{error}</p>}

        <button type="submit" class="btn btn-primary btn-full" disabled={joining}>
          {joining ? '接続中...' : '通話に参加'}
        </button>
      </form>
    </section>
  );
}

render(
  <DevicesProvider>
    <App />
  </DevicesProvider>,
  document.getElementById('root')!,
);
