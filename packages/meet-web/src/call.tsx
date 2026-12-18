import {
  ConnectionState,
  ExternalE2EEKeyProvider,
  LocalAudioTrack,
  Participant,
  RemoteAudioTrack,
  Room,
  RoomEvent,
  Track,
  isE2EESupported,
  type RoomEventCallbacks,
} from 'livekit-client';
import { useEffect, useReducer, useRef, useState } from 'preact/hooks';
import { ChatPanel, useChat } from './chat';
import { Icon, MediaButton, MediaControlButtons } from './components';
import {
  DEVICE_KINDS,
  getAudioCaptureOptions,
  supportsSpeakerSelection,
  useDevices,
  type DevicesApi,
} from './devices';
import { AnchoredPopover, usePopover } from './popover';

const SYNC_EVENTS = [
  RoomEvent.ParticipantConnected,
  RoomEvent.ParticipantDisconnected,
  RoomEvent.TrackSubscribed,
  RoomEvent.TrackUnsubscribed,
  RoomEvent.TrackMuted,
  RoomEvent.TrackUnmuted,
  RoomEvent.LocalTrackPublished,
  RoomEvent.LocalTrackUnpublished,
] as const;

interface JoinTokenResponse {
  serverUrl: string;
  token: string;
  roomName?: string;
}

export interface ConnectedRoom {
  readonly room: Room;
  readonly roomName?: string;
  readonly initialE2eeError: boolean;
  readonly dispose: () => void;
}

export async function connectLiveKitRoom(params: {
  roomId: string;
  passphrase: string;
  displayName: string;
  micEnabled: boolean;
  camEnabled: boolean;
  devices: DevicesApi;
}): Promise<ConnectedRoom> {
  const { roomId, passphrase, displayName, micEnabled, camEnabled, devices } = params;
  if (!passphrase || !isE2EESupported()) {
    throw new Error('E2EE が有効でないため接続できません。');
  }

  const res = await fetch(`/api/rooms/${encodeURIComponent(roomId)}/token`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    cache: 'no-store',
    body: JSON.stringify({ name: displayName }),
  });
  if (!res.ok) {
    const errBody = (await res.json().catch(() => ({}))) as { error?: string };
    throw new Error(errBody.error || '通話への参加が拒否されました。');
  }
  const { serverUrl, token, roomName } = (await res.json()) as JoinTokenResponse;

  const keyProvider = new ExternalE2EEKeyProvider();
  const e2eeWorker = new Worker('/assets/livekit-client.e2ee.worker.js');
  const room = new Room({
    adaptiveStream: true,
    dynacast: true,
    webAudioMix: true,
    audioCaptureDefaults: getAudioCaptureOptions(
      devices.audioProcessing,
      devices.selected.audioinput,
    ),
    videoCaptureDefaults: devices.selected.videoinput
      ? { deviceId: devices.selected.videoinput }
      : undefined,
    encryption: { keyProvider, worker: e2eeWorker },
  });

  let disposed = false;
  const dispose = () => {
    if (disposed) return;
    disposed = true;
    room.removeAllListeners();
    room.disconnect().catch(() => {});
    e2eeWorker.terminate();
  };

  // Capture events that may fire during connect() / initial track publishing before CallView mounts.
  let initialE2eeError = false;
  let disconnectedEarly = false;
  const onEarlyEncError = () => {
    initialE2eeError = true;
  };
  const onEarlyDisconnect = () => {
    disconnectedEarly = true;
  };
  room.on(RoomEvent.EncryptionError, onEarlyEncError);
  room.on(RoomEvent.Disconnected, onEarlyDisconnect);

  try {
    await keyProvider.setKey(passphrase);
    await room.setE2EEEnabled(true);
    await room.connect(serverUrl, token);

    if (supportsSpeakerSelection && devices.selected.audiooutput) {
      room.switchActiveDevice('audiooutput', devices.selected.audiooutput).catch(() => {});
    }
    if (micEnabled) {
      await room.localParticipant.setMicrophoneEnabled(true).catch(() => {});
    }
    if (camEnabled) {
      await room.localParticipant.setCameraEnabled(true).catch(() => {});
    }
    if (disconnectedEarly || room.state === ConnectionState.Disconnected) {
      throw new Error('接続が切断されました。');
    }

    room.off(RoomEvent.EncryptionError, onEarlyEncError);
    room.off(RoomEvent.Disconnected, onEarlyDisconnect);
    return { room, roomName, initialE2eeError, dispose };
  } catch (err) {
    dispose();
    throw err;
  }
}

function initialOf(name: string): string {
  return Array.from((name || '?').trim())[0]?.toUpperCase() || '?';
}

function getActiveVideoTrack(participant: Participant, source: Track.Source): Track | null {
  const pub = participant.getTrackPublication(source);
  return pub?.track && !pub.isMuted && pub.track.kind === Track.Kind.Video ? pub.track : null;
}

function useAttachTrack<T extends HTMLMediaElement>(track: Track) {
  const ref = useRef<T>(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    track.attach(el);
    return () => {
      track.detach(el);
    };
  }, [track]);
  return ref;
}

function TrackVideo({ track, muted }: { track: Track; muted?: boolean }) {
  const ref = useAttachTrack<HTMLVideoElement>(track);
  return <video ref={ref} autoplay playsInline muted={muted} />;
}

function RemoteAudioEl({ track, volume }: { track: RemoteAudioTrack; volume: number }) {
  const ref = useAttachTrack<HTMLAudioElement>(track);
  useEffect(() => {
    track.setVolume(volume);
  }, [track, volume]);
  return <audio ref={ref} autoplay />;
}

function useRoomDeviceSync(room: Room, devices: DevicesApi) {
  const audioInputRef = useRef(devices.selected.audioinput);
  audioInputRef.current = devices.selected.audioinput;

  const prevSelectedRef = useRef(devices.selected);
  useEffect(() => {
    const prev = prevSelectedRef.current;
    prevSelectedRef.current = devices.selected;
    for (const kind of DEVICE_KINDS) {
      if (kind === 'audiooutput' && !supportsSpeakerSelection) continue;
      const nextId = devices.selected[kind];
      if (nextId && nextId !== prev[kind]) {
        room.switchActiveDevice(kind, nextId).catch(() => {});
      }
    }
  }, [room, devices.selected]);

  const prevAudioProcRef = useRef(devices.audioProcessing);
  useEffect(() => {
    if (prevAudioProcRef.current === devices.audioProcessing) return;
    prevAudioProcRef.current = devices.audioProcessing;
    const opts = getAudioCaptureOptions(devices.audioProcessing, audioInputRef.current);
    room.options.audioCaptureDefaults = { ...room.options.audioCaptureDefaults, ...opts };
    const track = room.localParticipant.getTrackPublication(Track.Source.Microphone)?.track;
    if (track instanceof LocalAudioTrack) {
      track.restartTrack(opts).catch(() => {});
    }
  }, [room, devices.audioProcessing]);
}

function useFocusedTile<T extends { id: string; kind: 'screen' | 'participant' }>(
  tiles: readonly T[],
) {
  const [focusedId, setFocusedId] = useState<string | null>(null);
  const prevScreensRef = useRef<Set<string>>(new Set());

  const screenIds = tiles.filter((t) => t.kind === 'screen').map((t) => t.id);
  const addedScreen = screenIds.find((id) => !prevScreensRef.current.has(id));

  let effectiveId = focusedId;
  if (addedScreen) {
    effectiveId = addedScreen;
  } else if (effectiveId && (tiles.length <= 1 || !tiles.some((t) => t.id === effectiveId))) {
    effectiveId = screenIds[0] ?? null;
  }

  useEffect(() => {
    prevScreensRef.current = new Set(screenIds);
    if (effectiveId !== focusedId) setFocusedId(effectiveId);
  });

  const focusedTile =
    tiles.length > 1 && effectiveId ? (tiles.find((t) => t.id === effectiveId) ?? null) : null;
  const stripTiles = focusedTile ? tiles.filter((t) => t.id !== focusedTile.id) : [];

  const toggleFocus = (id: string) => {
    if (tiles.length <= 1) return;
    setFocusedId((prev) => (prev === id ? null : id));
  };

  return { focusedTile, stripTiles, toggleFocus };
}

export function CallView({
  connected,
  roomName,
  onDisconnected,
}: {
  connected: ConnectedRoom;
  roomName: string;
  onDisconnected: () => void;
}) {
  const { room, dispose } = connected;
  const devices = useDevices();
  const [, bump] = useReducer((n: number, _?: unknown) => n + 1, 0);

  const [activeSpeakers, setActiveSpeakers] = useState<Set<string>>(
    () => new Set(room.activeSpeakers.map((p) => p.identity)),
  );
  const [canPlaybackAudio, setCanPlaybackAudio] = useState(() => room.canPlaybackAudio);
  const [e2eeError, setE2eeError] = useState(connected.initialE2eeError);
  const [reconnecting, setReconnecting] = useState(
    () => room.state === ConnectionState.Reconnecting,
  );
  const [participantVolumes, setParticipantVolumes] = useState<Record<string, number>>({});
  const [chatOpen, setChatOpen] = useState(false);
  const [keyboardViewportHeight, setKeyboardViewportHeight] = useState<number | null>(null);

  const chat = useChat(room, chatOpen);
  useRoomDeviceSync(room, devices);

  useEffect(() => {
    const viewport = window.visualViewport;
    if (!chatOpen || !viewport) {
      setKeyboardViewportHeight(null);
      return;
    }

    const update = () => {
      // Small viewport changes can come from browser chrome, not the keyboard.
      const inset = document.documentElement.clientHeight - viewport.height;
      setKeyboardViewportHeight(
        Math.abs(viewport.scale - 1) < 0.01 && viewport.height > 0 && inset > 120
          ? Math.round(viewport.height)
          : null,
      );
    };

    update();
    viewport.addEventListener('resize', update);
    window.addEventListener('resize', update);
    return () => {
      viewport.removeEventListener('resize', update);
      window.removeEventListener('resize', update);
    };
  }, [chatOpen]);

  // Dedicated lifecycle cleanup: depends ONLY on [room, dispose]
  useEffect(() => {
    const onBeforeUnload = () => void room.disconnect();
    window.addEventListener('beforeunload', onBeforeUnload);
    return () => {
      window.removeEventListener('beforeunload', onBeforeUnload);
      dispose();
    };
  }, [room, dispose]);

  useEffect(() => {
    const cleanups: (() => void)[] = [];
    const on = <E extends keyof RoomEventCallbacks>(ev: E, fn: RoomEventCallbacks[E]) => {
      room.on(ev, fn);
      cleanups.push(() => room.off(ev, fn));
    };

    for (const ev of SYNC_EVENTS) on(ev, bump);
    on(RoomEvent.ActiveSpeakersChanged, (speakers) =>
      setActiveSpeakers(new Set(speakers.map((p) => p.identity))),
    );
    on(RoomEvent.AudioPlaybackStatusChanged, () => setCanPlaybackAudio(room.canPlaybackAudio));
    on(RoomEvent.EncryptionError, () => setE2eeError(true));
    on(RoomEvent.ConnectionStateChanged, (state) =>
      setReconnecting(state === ConnectionState.Reconnecting),
    );
    on(RoomEvent.Disconnected, onDisconnected);

    return () => cleanups.forEach((fn) => fn());
  }, [room, onDisconnected]);

  const lp = room.localParticipant;
  const remoteParticipants = Array.from(room.remoteParticipants.values());
  const participants: Participant[] = [lp, ...remoteParticipants];

  const tiles = [
    ...participants.flatMap((participant) => {
      const track = getActiveVideoTrack(participant, Track.Source.ScreenShare);
      return track
        ? [{ id: `screen:${participant.identity}`, kind: 'screen' as const, participant, track }]
        : [];
    }),
    ...participants.map((participant) => ({
      id: `participant:${participant.identity}`,
      kind: 'participant' as const,
      participant,
    })),
  ];

  const { focusedTile, stripTiles, toggleFocus } = useFocusedTile(tiles);

  const renderTile = (tile: (typeof tiles)[number]) => {
    if (tile.kind === 'screen') {
      const { participant, track } = tile;
      return (
        <div
          key={tile.id}
          class="tile is-screen is-clickable"
          onClick={() => toggleFocus(tile.id)}
        >
          <TrackVideo track={track} muted={participant === lp} />
          <div class="tile-label">
            <span>{participant.name || participant.identity} の画面</span>
          </div>
        </div>
      );
    }
    const { participant } = tile;
    return (
      <ParticipantTile
        key={tile.id}
        participant={participant}
        isLocal={participant === lp}
        speaking={activeSpeakers.has(participant.identity)}
        volume={participantVolumes[participant.identity] ?? 1}
        onSelect={tiles.length > 1 ? () => toggleFocus(tile.id) : undefined}
        onVolumeChange={(vol) =>
          setParticipantVolumes((prev) => ({ ...prev, [participant.identity]: vol }))
        }
      />
    );
  };

  const remoteAudios = remoteParticipants.flatMap((p) =>
    Array.from(p.audioTrackPublications.values()).flatMap((pub) =>
      pub.track instanceof RemoteAudioTrack
        ? [{ trackSid: pub.trackSid, identity: p.identity, track: pub.track }]
        : [],
    ),
  );

  const enableAudioPlayback = async () => {
    await room.startAudio().catch(() => {});
    devices.setSpeakerMuted(false);
    setCanPlaybackAudio(room.canPlaybackAudio);
  };

  const toggleSpeaker = () => {
    if (!canPlaybackAudio) {
      void enableAudioPlayback();
      return;
    }
    devices.setSpeakerMuted((m) => !m);
  };

  const toggleTrack = async (action: () => Promise<unknown>, kind?: 'audioinput' | 'videoinput') => {
    await action().catch(() => {});
    bump(null);
    if (kind && !devices.devices[kind].some((d) => d.label)) {
      await devices.refresh();
    }
  };

  const chatLabel =
    chat.unreadCount > 0 ? `チャット（${chat.unreadCount}件の未読）` : 'チャット';

  const chatViewportHeight = chatOpen ? keyboardViewportHeight : null;

  return (
    <section
      class="call-layout"
      data-chat-keyboard={chatViewportHeight === null ? undefined : ''}
      style={
        chatViewportHeight === null
          ? undefined
          : { '--chat-viewport-height': `${chatViewportHeight}px` }
      }
    >
      <header class="call-header">
        <div class="call-header-left">
          <h1>{roomName}</h1>
          <span class="badge">{participants.length}人</span>
          {reconnecting && <span class="badge badge-warn">再接続中...</span>}
        </div>
      </header>

      {!canPlaybackAudio && (
        <div class="call-banner" role="alert">
          <span>音声の自動再生が無効になっています。音声を聞くには</span>
          <button type="button" class="link-btn" onClick={() => void enableAudioPlayback()}>
            有効化
          </button>
          <span>してください。</span>
        </div>
      )}
      {e2eeError && (
        <div class="call-banner" role="alert">
          <span>
            暗号化エラーが発生しました。招待リンクの暗号化鍵（# 以降）が一致しているか確認してください。
          </span>
        </div>
      )}

      <div class="call-body">
        <div class={`stage${focusedTile ? ' is-focused' : ''}`}>
          {focusedTile ? (
            <>
              <div class="focus-main">{renderTile(focusedTile)}</div>
              <div class="tile-strip">{stripTiles.map(renderTile)}</div>
            </>
          ) : (
            <div class="participant-grid">{tiles.map(renderTile)}</div>
          )}
        </div>

        {chatOpen && (
          <ChatPanel
            messages={chat.messages}
            draft={chat.draft}
            onDraftChange={chat.setDraft}
            onSend={chat.send}
            onClose={() => setChatOpen(false)}
          />
        )}
      </div>

      <footer class="control-bar">
        <MediaControlButtons
          micOn={lp.isMicrophoneEnabled}
          camOn={lp.isCameraEnabled}
          speakerMuted={devices.speakerMuted}
          audioBlocked={!canPlaybackAudio}
          onToggleMic={() =>
            void toggleTrack(() => lp.setMicrophoneEnabled(!lp.isMicrophoneEnabled), 'audioinput')
          }
          onToggleCam={() =>
            void toggleTrack(() => lp.setCameraEnabled(!lp.isCameraEnabled), 'videoinput')
          }
          onToggleSpeaker={toggleSpeaker}
        />
        <MediaButton
          icon="icon-screen"
          pressed={lp.isScreenShareEnabled}
          label={lp.isScreenShareEnabled ? '画面共有を停止' : '画面共有'}
          visualState={lp.isScreenShareEnabled ? 'active' : undefined}
          onClick={() => void toggleTrack(() => lp.setScreenShareEnabled(!lp.isScreenShareEnabled))}
        />
        <MediaButton
          icon="icon-chat"
          pressed={chatOpen}
          label={chatLabel}
          visualState={chatOpen ? 'active' : undefined}
          onClick={() => setChatOpen((o) => !o)}
        >
          {chat.unreadCount > 0 && <span class="unread-badge">{chat.unreadCount}</span>}
        </MediaButton>
        <MediaButton
          icon="icon-leave"
          label="退室"
          danger
          onClick={() => void room.disconnect()}
        />
      </footer>

      <div hidden>
        {remoteAudios.map((item) => (
          <RemoteAudioEl
            key={item.trackSid}
            track={item.track}
            volume={devices.speakerMuted ? 0 : (participantVolumes[item.identity] ?? 1)}
          />
        ))}
      </div>
    </section>
  );
}

const MAX_VOLUME_PCT = 300;

function ParticipantTile({
  participant,
  isLocal,
  speaking,
  volume,
  onSelect,
  onVolumeChange,
}: {
  participant: Participant;
  isLocal: boolean;
  speaking: boolean;
  volume: number;
  onSelect?: () => void;
  onVolumeChange: (vol: number) => void;
}) {
  const popover = usePopover<HTMLButtonElement>();

  const displayName = participant.name || participant.identity;
  const camTrack = getActiveVideoTrack(participant, Track.Source.Camera);
  const micPub = participant.getTrackPublication(Track.Source.Microphone);
  const isMuted = !(micPub && !micPub.isMuted);
  const pct = Math.round(volume * 100);
  const volMuted = volume === 0;
  const setPct = (next: number) => {
    const clamped = Math.min(MAX_VOLUME_PCT, Math.max(0, next));
    if (clamped !== pct) onVolumeChange(clamped / 100);
  };

  return (
    <div
      class={`tile${isLocal ? ' is-local-camera' : ''}${speaking ? ' is-speaking' : ''}${onSelect ? ' is-clickable' : ''}`}
      onClick={
        onSelect
          ? (e) => {
              if ((e.target as Element | null)?.closest('button, input, [popover]')) return;
              onSelect();
            }
          : undefined
      }
      onContextMenu={isLocal ? undefined : popover.onContextMenu}
    >
      {camTrack ? (
        <TrackVideo track={camTrack} muted={isLocal} />
      ) : (
        <div class="tile-avatar">{initialOf(displayName)}</div>
      )}
      <div class="tile-label">
        <span>{isLocal ? `${displayName} (自分)` : displayName}</span>
        {isMuted && (
          <span class="tile-muted" aria-label="ミュート">
            <Icon id="icon-mic-off" small />
          </span>
        )}
      </div>
      {!isLocal && (
        <>
          <button
            ref={popover.anchorRef}
            type="button"
            class="tile-vol-btn"
            {...popover.triggerProps}
            aria-haspopup="dialog"
            aria-label="音量を調整"
            title={`音量: ${pct}%`}
            data-muted={String(volMuted)}
          >
            <Icon id={volMuted ? 'icon-speaker-off' : 'icon-speaker'} small />
          </button>
          <AnchoredPopover popover={popover} role="dialog">
            <div
              class="volume-control"
              onWheel={(e) => {
                if (e.deltaY === 0) return;
                e.preventDefault();
                setPct(pct - Math.sign(e.deltaY));
              }}
            >
              <div class="volume-header">
                <span>{displayName} の音量</span>
                <span>{pct}%</span>
              </div>
              <input
                type="range"
                class="volume-slider"
                min={0}
                max={MAX_VOLUME_PCT}
                step={1}
                value={pct}
                aria-label={`${displayName} の音量`}
                onInput={(e) => setPct(Number(e.currentTarget.value))}
              />
            </div>
          </AnchoredPopover>
        </>
      )}
    </div>
  );
}
