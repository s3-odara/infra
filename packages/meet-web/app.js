(() => {
  'use strict';

  const LK = window.LivekitClient;
  const CHAT_TOPIC = 'chat';
  const MAX_CHAT_MESSAGES = 200;
  const textEncoder = new TextEncoder();
  const textDecoder = new TextDecoder();

  const el = {
    app: document.getElementById('app'),
    viewStatus: document.getElementById('view-status'),
    statusTitle: document.getElementById('status-title'),
    statusMessage: document.getElementById('status-message'),
    statusActions: document.getElementById('status-actions'),
    btnRetry: document.getElementById('btn-retry'),

    viewPrejoin: document.getElementById('view-prejoin'),
    prejoinRoomName: document.getElementById('prejoin-room-name'),
    prejoinE2eeBadge: document.getElementById('prejoin-e2ee-badge'),
    previewVideo: document.getElementById('preview-video'),
    previewPlaceholder: document.getElementById('preview-placeholder'),
    btnPrejoinMic: document.getElementById('btn-prejoin-mic'),
    btnPrejoinCam: document.getElementById('btn-prejoin-cam'),
    prejoinForm: document.getElementById('prejoin-form'),
    inputName: document.getElementById('input-name'),
    prejoinMicSelect: document.getElementById('prejoin-mic-select'),
    prejoinCamSelect: document.getElementById('prejoin-cam-select'),
    prejoinSpeakerField: document.getElementById('prejoin-speaker-field'),
    prejoinSpeakerSelect: document.getElementById('prejoin-speaker-select'),
    prejoinError: document.getElementById('prejoin-error'),
    btnJoin: document.getElementById('btn-join'),

    viewCall: document.getElementById('view-call'),
    callRoomName: document.getElementById('call-room-name'),
    callParticipantCount: document.getElementById('call-participant-count'),
    callE2eeBadge: document.getElementById('call-e2ee-badge'),
    callConnState: document.getElementById('call-conn-state'),
    btnEnableAudio: document.getElementById('btn-enable-audio'),
    screenshareGrid: document.getElementById('screenshare-grid'),
    participantGrid: document.getElementById('participant-grid'),

    chatPanel: document.getElementById('chat-panel'),
    btnCloseChat: document.getElementById('btn-close-chat'),
    chatMessages: document.getElementById('chat-messages'),
    chatForm: document.getElementById('chat-form'),
    chatInput: document.getElementById('chat-input'),
    chatUnread: document.getElementById('chat-unread'),

    devicesPanel: document.getElementById('devices-panel'),
    btnCloseDevices: document.getElementById('btn-close-devices'),
    callMicSelect: document.getElementById('call-mic-select'),
    callCamSelect: document.getElementById('call-cam-select'),
    callSpeakerField: document.getElementById('call-speaker-field'),
    callSpeakerSelect: document.getElementById('call-speaker-select'),

    btnMic: document.getElementById('btn-mic'),
    btnCam: document.getElementById('btn-cam'),
    btnScreen: document.getElementById('btn-screen'),
    btnDevices: document.getElementById('btn-devices'),
    btnChat: document.getElementById('btn-chat'),
    btnLeave: document.getElementById('btn-leave'),
    audioSink: document.getElementById('audio-sink'),
  };

  const supportsSpeakerSelection =
    typeof HTMLMediaElement !== 'undefined' &&
    'setSinkId' in HTMLMediaElement.prototype;

  const state = {
    roomId: null,
    passphrase: '',
    roomName: '',
    prejoinMic: true,
    prejoinCam: false,
    selectedDevices: {
      audioinput: '',
      videoinput: '',
      audiooutput: '',
    },
    previewStream: null,
    room: null,
    e2eeWorker: null,
    unreadCount: 0,
    activeSpeakers: new Set(),
    cameraTiles: new Map(),
    screenTiles: new Map(),
    remoteAudioElements: new Map(),
  };

  const DEVICE_CONFIGS = [
    {
      kind: 'audioinput',
      label: 'マイク',
      prejoinSelect: el.prejoinMicSelect,
      callSelect: el.callMicSelect,
      fields: [],
      supported: true,
    },
    {
      kind: 'videoinput',
      label: 'カメラ',
      prejoinSelect: el.prejoinCamSelect,
      callSelect: el.callCamSelect,
      fields: [],
      supported: true,
    },
    {
      kind: 'audiooutput',
      label: 'スピーカー',
      prejoinSelect: el.prejoinSpeakerSelect,
      callSelect: el.callSpeakerSelect,
      fields: [el.prejoinSpeakerField, el.callSpeakerField],
      supported: supportsSpeakerSelection,
    },
  ];

  function setToggleButton(button, isOn, onText, offText, mode = 'off') {
    button.textContent = isOn ? onText : offText;
    button.setAttribute('aria-pressed', String(isOn));
    if (mode === 'off') {
      button.classList.toggle('is-off', !isOn);
    } else if (mode === 'active') {
      button.classList.toggle('is-active', isOn);
    }
  }

  function parseRoute() {
    const match = /^\/r\/([A-Za-z0-9_-]{16,64})\/?$/.exec(window.location.pathname);
    state.roomId = match ? match[1] : null;
    state.passphrase = window.location.hash ? window.location.hash.slice(1) : '';
  }

  function showView(name) {
    el.viewStatus.hidden = name !== 'status';
    el.viewPrejoin.hidden = name !== 'prejoin';
    el.viewCall.hidden = name !== 'call';
    el.app.classList.toggle('in-call', name === 'call');
  }

  function showStatus(title, message, canRetry = false) {
    stopPreview();
    el.statusTitle.textContent = title;
    el.statusMessage.textContent = message;
    el.statusActions.hidden = !canRetry;
    showView('status');
  }

  function showE2eeEnabledBadges() {
    for (const badge of [el.prejoinE2eeBadge, el.callE2eeBadge]) {
      badge.hidden = false;
      badge.classList.remove('badge-warn');
      badge.classList.add('badge-ok');
      badge.textContent = 'E2EE 有効';
    }
  }

  function stopPreview() {
    if (state.previewStream) {
      for (const track of state.previewStream.getTracks()) {
        track.stop();
      }
      state.previewStream = null;
    }
    el.previewVideo.srcObject = null;
    el.previewPlaceholder.hidden = false;
  }

  async function updatePreviewCamera() {
    stopPreview();
    if (!state.prejoinCam || !navigator.mediaDevices?.getUserMedia) {
      return;
    }
    try {
      const camId = state.selectedDevices.videoinput;
      const stream = await navigator.mediaDevices.getUserMedia({
        video: camId ? { deviceId: { exact: camId } } : true,
        audio: false,
      });
      state.previewStream = stream;
      el.previewVideo.srcObject = stream;
      el.previewPlaceholder.hidden = true;
      await refreshDeviceLists();
    } catch {
      state.prejoinCam = false;
      syncPrejoinButtons();
      showPrejoinError('カメラの起動に失敗しました。権限を確認してください。');
    }
  }

  function syncPrejoinButtons() {
    setToggleButton(el.btnPrejoinMic, state.prejoinMic, 'マイク: ON', 'マイク: OFF', 'off');
    setToggleButton(el.btnPrejoinCam, state.prejoinCam, 'カメラ: ON', 'カメラ: OFF', 'off');
  }

  function showPrejoinError(msg) {
    el.prejoinError.hidden = !msg;
    el.prejoinError.textContent = msg || '';
  }

  function fillSelect(selectEl, devices, selectedId, fallbackPrefix) {
    selectEl.replaceChildren();
    if (devices.length === 0) {
      const opt = document.createElement('option');
      opt.value = '';
      opt.textContent = 'デバイスが見つかりません';
      selectEl.appendChild(opt);
      selectEl.disabled = true;
      return '';
    }
    selectEl.disabled = false;
    devices.forEach((device, idx) => {
      const opt = document.createElement('option');
      opt.value = device.deviceId;
      opt.textContent = device.label || `${fallbackPrefix} ${idx + 1}`;
      selectEl.appendChild(opt);
    });
    const chosen = devices.some((d) => d.deviceId === selectedId)
      ? selectedId
      : devices[0].deviceId;
    selectEl.value = chosen;
    return chosen;
  }

  async function refreshDeviceLists() {
    if (!navigator.mediaDevices?.enumerateDevices) {
      return;
    }
    try {
      const allDevices = await navigator.mediaDevices.enumerateDevices();
      for (const cfg of DEVICE_CONFIGS) {
        const list = allDevices.filter((d) => d.kind === cfg.kind);
        const visible = cfg.supported && (cfg.fields.length === 0 || list.length > 0);
        for (const field of cfg.fields) {
          field.hidden = !visible;
        }
        if (!visible) continue;
        const chosen = fillSelect(
          cfg.prejoinSelect,
          list,
          state.selectedDevices[cfg.kind],
          cfg.label,
        );
        state.selectedDevices[cfg.kind] = chosen;
        fillSelect(cfg.callSelect, list, chosen, cfg.label);
      }
    } catch {
      // Ignore enumeration errors before permissions are granted.
    }
  }

  async function applyDeviceSelection(kind, deviceId, fromPrejoin) {
    state.selectedDevices[kind] = deviceId;
    const cfg = DEVICE_CONFIGS.find((c) => c.kind === kind);
    if (cfg) {
      cfg.prejoinSelect.value = deviceId;
      cfg.callSelect.value = deviceId;
    }
    if (fromPrejoin) {
      if (kind === 'videoinput' && state.prejoinCam) {
        await updatePreviewCamera();
      }
      return;
    }
    if (!state.room || !deviceId) return;
    await state.room.switchActiveDevice(kind, deviceId).catch(() => {});
    if (kind === 'audiooutput' && supportsSpeakerSelection) {
      for (const { audioEl } of state.remoteAudioElements.values()) {
        if (typeof audioEl.setSinkId === 'function') {
          audioEl.setSinkId(deviceId).catch(() => {});
        }
      }
    }
  }

  async function loadRoom() {
    parseRoute();
    if (!LK) {
      showStatus('読み込みエラー', 'LiveKit クライアントの読み込みに失敗しました。', true);
      return;
    }
    if (!state.roomId) {
      showStatus('Odarah Meet', '招待リンクから通話に参加してください。', false);
      return;
    }
    // Fail-closed: refuse to connect without an E2EE passphrase or browser support.
    if (!state.passphrase) {
      showStatus(
        '暗号化鍵が見つかりません',
        '招待リンクの # 以降（暗号化鍵）が欠けています。完全なリンクから開き直してください。',
        false,
      );
      return;
    }
    if (typeof LK.isE2EESupported !== 'function' || !LK.isE2EESupported()) {
      showStatus(
        '非対応のブラウザです',
        'このブラウザはエンドツーエンド暗号化（E2EE）に対応していないため通話に参加できません。',
        false,
      );
      return;
    }

    showStatus('確認中...', '通話ルームを確認しています。', false);
    try {
      const res = await fetch(`/api/rooms/${encodeURIComponent(state.roomId)}`, {
        cache: 'no-store',
      });
      if (!res.ok) {
        showStatus('通話が見つかりません', 'この通話リンクは無効か、すでに閉鎖されています。', true);
        return;
      }
      const data = await res.json();
      state.roomName = data.name || '通話';
      document.title = `${state.roomName} - Odarah Meet`;
      el.prejoinRoomName.textContent = state.roomName;
      el.callRoomName.textContent = state.roomName;

      const savedName = sessionStorage.getItem('meet_display_name');
      if (savedName && !el.inputName.value) {
        el.inputName.value = savedName;
      }
      showE2eeEnabledBadges();
      syncPrejoinButtons();
      showPrejoinError('');
      showView('prejoin');
      await refreshDeviceLists();
    } catch {
      showStatus('接続エラー', 'サーバーと通信できませんでした。', true);
    }
  }

  function initialOf(name) {
    const trimmed = (name || '?').trim();
    return Array.from(trimmed)[0]?.toUpperCase() || '?';
  }

  function createTileEntry(isLocal, isScreen) {
    const root = document.createElement('div');
    root.className = 'tile';
    if (isScreen) {
      root.classList.add('is-screen');
    } else if (isLocal) {
      root.classList.add('is-local-camera');
    }

    const avatarEl = document.createElement('div');
    avatarEl.className = 'tile-avatar';

    const labelEl = document.createElement('div');
    labelEl.className = 'tile-label';
    const nameEl = document.createElement('span');
    const mutedEl = document.createElement('span');
    mutedEl.className = 'tile-muted';
    mutedEl.textContent = 'ミュート';
    mutedEl.hidden = true;
    labelEl.append(nameEl, mutedEl);

    root.append(avatarEl, labelEl);
    return {
      root,
      avatarEl,
      labelEl,
      nameEl,
      mutedEl,
      videoEl: null,
      attachedTrack: null,
      isLocal,
      isScreen,
    };
  }

  function detachTileTrack(entry) {
    if (entry.attachedTrack && entry.videoEl) {
      entry.attachedTrack.detach(entry.videoEl);
    }
    if (entry.videoEl) {
      entry.videoEl.remove();
      entry.videoEl = null;
    }
    entry.attachedTrack = null;
  }

  function removeTile(map, identity) {
    const entry = map.get(identity);
    if (!entry) return;
    detachTileTrack(entry);
    entry.root.remove();
    map.delete(identity);
  }

  function syncTile(map, container, participant, videoTrack, isScreen) {
    const isLocal = participant === state.room?.localParticipant;
    let entry = map.get(participant.identity);
    if (!entry) {
      entry = createTileEntry(isLocal, isScreen);
      map.set(participant.identity, entry);
      container.appendChild(entry.root);
    }

    const displayName = participant.name || participant.identity;
    entry.nameEl.textContent = isScreen
      ? `${displayName} の画面`
      : isLocal
        ? `${displayName} (自分)`
        : displayName;
    entry.avatarEl.textContent = initialOf(displayName);

    if (!isScreen) {
      const micPub = participant.getTrackPublication(LK.Track.Source.Microphone);
      entry.mutedEl.hidden = Boolean(micPub && !micPub.isMuted);
      entry.root.classList.toggle('is-speaking', state.activeSpeakers.has(participant.identity));
    }

    if (entry.attachedTrack !== videoTrack) {
      detachTileTrack(entry);
      if (videoTrack) {
        const video = videoTrack.attach();
        video.playsInline = true;
        video.autoplay = true;
        if (isLocal) {
          video.muted = true;
        }
        entry.root.insertBefore(video, entry.labelEl);
        entry.videoEl = video;
        entry.attachedTrack = videoTrack;
      }
    }
    entry.avatarEl.hidden = Boolean(entry.videoEl);
  }

  function syncParticipants() {
    const room = state.room;
    if (!room) return;

    const participants = [
      room.localParticipant,
      ...Array.from(room.remoteParticipants.values()),
    ];
    el.callParticipantCount.textContent = `${participants.length}人`;

    const activeIds = new Set();
    const activeScreenIds = new Set();

    for (const participant of participants) {
      const id = participant.identity;
      activeIds.add(id);

      const camPub = participant.getTrackPublication(LK.Track.Source.Camera);
      const camTrack = camPub?.track && !camPub.isMuted ? camPub.track : null;
      syncTile(state.cameraTiles, el.participantGrid, participant, camTrack, false);

      const screenPub = participant.getTrackPublication(LK.Track.Source.ScreenShare);
      const screenTrack = screenPub?.track && !screenPub.isMuted ? screenPub.track : null;
      if (screenTrack) {
        activeScreenIds.add(id);
        syncTile(state.screenTiles, el.screenshareGrid, participant, screenTrack, true);
      }
    }

    for (const id of Array.from(state.cameraTiles.keys())) {
      if (!activeIds.has(id)) {
        removeTile(state.cameraTiles, id);
      }
    }
    for (const id of Array.from(state.screenTiles.keys())) {
      if (!activeScreenIds.has(id)) {
        removeTile(state.screenTiles, id);
      }
    }
    el.screenshareGrid.hidden = state.screenTiles.size === 0;
  }

  function updateSpeakingIndicators() {
    for (const [identity, entry] of state.cameraTiles.entries()) {
      entry.root.classList.toggle('is-speaking', state.activeSpeakers.has(identity));
    }
  }

  function attachRemoteAudio(track, publication) {
    if (track.kind !== LK.Track.Kind.Audio) return;
    detachRemoteAudio(publication.trackSid);
    const audioEl = track.attach();
    audioEl.autoplay = true;
    const speakerId = state.selectedDevices.audiooutput;
    if (supportsSpeakerSelection && speakerId && typeof audioEl.setSinkId === 'function') {
      audioEl.setSinkId(speakerId).catch(() => {});
    }
    el.audioSink.appendChild(audioEl);
    state.remoteAudioElements.set(publication.trackSid, { track, audioEl });
  }

  function detachRemoteAudio(trackSid) {
    const existing = state.remoteAudioElements.get(trackSid);
    if (existing) {
      existing.track.detach(existing.audioEl);
      existing.audioEl.remove();
      state.remoteAudioElements.delete(trackSid);
    }
  }

  function clearRemoteAudio() {
    for (const trackSid of Array.from(state.remoteAudioElements.keys())) {
      detachRemoteAudio(trackSid);
    }
  }

  function syncCallControls() {
    const lp = state.room?.localParticipant;
    if (!lp) return;

    setToggleButton(el.btnMic, lp.isMicrophoneEnabled, 'マイク ON', 'マイク OFF', 'off');
    setToggleButton(el.btnCam, lp.isCameraEnabled, 'カメラ ON', 'カメラ OFF', 'off');
    setToggleButton(el.btnScreen, lp.isScreenShareEnabled, '共有停止', '画面共有', 'active');
  }

  function toggleSidePanel(panel) {
    const openChat = panel === 'chat' && el.chatPanel.hidden;
    const openDevices = panel === 'devices' && el.devicesPanel.hidden;

    el.chatPanel.hidden = !openChat;
    el.devicesPanel.hidden = !openDevices;

    el.btnChat.setAttribute('aria-pressed', String(openChat));
    el.btnChat.classList.toggle('is-active', openChat);
    el.btnDevices.setAttribute('aria-pressed', String(openDevices));
    el.btnDevices.classList.toggle('is-active', openDevices);

    if (openChat) {
      state.unreadCount = 0;
      el.chatUnread.hidden = true;
      el.chatInput.focus();
    }
    if (openDevices) {
      refreshDeviceLists();
    }
  }

  function appendChatMessage(senderName, text, isSelf) {
    const item = document.createElement('div');
    item.className = 'chat-item';

    const meta = document.createElement('div');
    meta.className = 'chat-meta';
    const senderEl = document.createElement('strong');
    senderEl.textContent = isSelf ? `${senderName} (自分)` : senderName;
    const timeEl = document.createElement('span');
    timeEl.textContent = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    meta.append(senderEl, timeEl);

    const body = document.createElement('p');
    body.className = 'chat-text';
    body.textContent = text;

    item.append(meta, body);
    el.chatMessages.appendChild(item);
    while (el.chatMessages.children.length > MAX_CHAT_MESSAGES) {
      el.chatMessages.firstElementChild?.remove();
    }
    el.chatMessages.scrollTop = el.chatMessages.scrollHeight;

    if (!isSelf && el.chatPanel.hidden) {
      state.unreadCount += 1;
      el.chatUnread.textContent = String(state.unreadCount);
      el.chatUnread.hidden = false;
    }
  }

  function cleanupCall() {
    clearRemoteAudio();
    for (const id of Array.from(state.cameraTiles.keys())) {
      removeTile(state.cameraTiles, id);
    }
    for (const id of Array.from(state.screenTiles.keys())) {
      removeTile(state.screenTiles, id);
    }
    el.screenshareGrid.hidden = true;
    if (state.room) {
      const room = state.room;
      state.room = null;
      room.removeAllListeners();
      room.disconnect().catch(() => {});
    }
    if (state.e2eeWorker) {
      state.e2eeWorker.terminate();
      state.e2eeWorker = null;
    }
    state.activeSpeakers.clear();
    state.unreadCount = 0;
    el.chatUnread.hidden = true;
    el.chatMessages.replaceChildren();
    el.chatPanel.hidden = true;
    el.devicesPanel.hidden = true;
    el.btnChat.classList.remove('is-active');
    el.btnDevices.classList.remove('is-active');
    el.btnEnableAudio.hidden = true;
    el.callConnState.hidden = true;
  }

  async function joinRoom(displayName) {
    showPrejoinError('');
    if (!state.passphrase || typeof LK.isE2EESupported !== 'function' || !LK.isE2EESupported()) {
      showPrejoinError('E2EE が有効でないため接続できません。');
      return;
    }

    el.btnJoin.disabled = true;
    el.btnJoin.textContent = '接続中...';

    try {
      stopPreview();

      const res = await fetch(`/api/rooms/${encodeURIComponent(state.roomId)}/token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        cache: 'no-store',
        body: JSON.stringify({ name: displayName }),
      });
      if (!res.ok) {
        const errBody = await res.json().catch(() => ({}));
        throw new Error(errBody.error || '通話への参加が拒否されました。');
      }
      const { serverUrl, token, roomName } = await res.json();
      if (roomName) {
        state.roomName = roomName;
        el.callRoomName.textContent = roomName;
      }

      const keyProvider = new LK.ExternalE2EEKeyProvider();
      state.e2eeWorker = new Worker('/assets/livekit-client.e2ee.worker.js');

      const room = new LK.Room({
        adaptiveStream: true,
        dynacast: true,
        audioCaptureDefaults: state.selectedDevices.audioinput
          ? { deviceId: state.selectedDevices.audioinput }
          : undefined,
        videoCaptureDefaults: state.selectedDevices.videoinput
          ? { deviceId: state.selectedDevices.videoinput }
          : undefined,
        encryption: {
          keyProvider,
          worker: state.e2eeWorker,
        },
      });
      state.room = room;

      await keyProvider.setKey(state.passphrase);
      await room.setE2EEEnabled(true);

      room.on(LK.RoomEvent.ParticipantConnected, syncParticipants);
      room.on(LK.RoomEvent.ParticipantDisconnected, (participant) => {
        for (const pub of participant.audioTrackPublications.values()) {
          detachRemoteAudio(pub.trackSid);
        }
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackSubscribed, (track, publication) => {
        if (track.kind === LK.Track.Kind.Audio) {
          attachRemoteAudio(track, publication);
        }
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackUnsubscribed, (track, publication) => {
        if (track.kind === LK.Track.Kind.Audio) {
          detachRemoteAudio(publication.trackSid);
        }
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackMuted, () => {
        syncCallControls();
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackUnmuted, () => {
        syncCallControls();
        syncParticipants();
      });
      room.on(LK.RoomEvent.LocalTrackPublished, () => {
        syncCallControls();
        syncParticipants();
      });
      room.on(LK.RoomEvent.LocalTrackUnpublished, () => {
        syncCallControls();
        syncParticipants();
      });
      room.on(LK.RoomEvent.ActiveSpeakersChanged, (speakers) => {
        state.activeSpeakers = new Set(speakers.map((p) => p.identity));
        updateSpeakingIndicators();
      });
      room.on(LK.RoomEvent.AudioPlaybackStatusChanged, () => {
        el.btnEnableAudio.hidden = room.canPlaybackAudio;
      });
      room.on(LK.RoomEvent.ConnectionStateChanged, (connState) => {
        if (connState === LK.ConnectionState.Reconnecting) {
          el.callConnState.textContent = '再接続中...';
          el.callConnState.hidden = false;
        } else {
          el.callConnState.hidden = true;
        }
      });
      room.on(LK.RoomEvent.DataReceived, (payload, participant, _kind, topic) => {
        if (topic !== CHAT_TOPIC) return;
        try {
          const parsed = JSON.parse(textDecoder.decode(payload));
          if (typeof parsed?.text === 'string' && parsed.text.trim()) {
            const sender = participant?.name || participant?.identity || '参加者';
            appendChatMessage(sender, parsed.text.slice(0, 1000), false);
          }
        } catch {
          // Ignore malformed chat payload.
        }
      });
      room.on(LK.RoomEvent.Disconnected, () => {
        cleanupCall();
        showStatus('通話から退出しました', '再参加する場合は下のボタンを押してください。', true);
      });

      await room.connect(serverUrl, token);

      if (supportsSpeakerSelection && state.selectedDevices.audiooutput) {
        room.switchActiveDevice('audiooutput', state.selectedDevices.audiooutput).catch(() => {});
      }

      if (state.prejoinMic) {
        try {
          await room.localParticipant.setMicrophoneEnabled(true);
        } catch {
          // Allow joining even if mic permission was denied.
        }
      }
      if (state.prejoinCam) {
        try {
          await room.localParticipant.setCameraEnabled(true);
        } catch {
          // Allow joining even if camera permission was denied.
        }
      }

      sessionStorage.setItem('meet_display_name', displayName);
      showView('call');
      el.btnEnableAudio.hidden = room.canPlaybackAudio;
      syncCallControls();
      syncParticipants();
      await refreshDeviceLists();
    } catch (err) {
      cleanupCall();
      showPrejoinError(err instanceof Error ? err.message : '接続に失敗しました。');
      showView('prejoin');
    } finally {
      el.btnJoin.disabled = false;
      el.btnJoin.textContent = '通話に参加';
    }
  }

  // Event listeners
  el.btnRetry.addEventListener('click', loadRoom);

  el.btnPrejoinMic.addEventListener('click', () => {
    state.prejoinMic = !state.prejoinMic;
    syncPrejoinButtons();
  });

  el.btnPrejoinCam.addEventListener('click', async () => {
    state.prejoinCam = !state.prejoinCam;
    syncPrejoinButtons();
    await updatePreviewCamera();
  });

  for (const cfg of DEVICE_CONFIGS) {
    cfg.prejoinSelect.addEventListener('change', () => {
      applyDeviceSelection(cfg.kind, cfg.prejoinSelect.value, true);
    });
    cfg.callSelect.addEventListener('change', () => {
      applyDeviceSelection(cfg.kind, cfg.callSelect.value, false);
    });
  }

  el.prejoinForm.addEventListener('submit', async (event) => {
    event.preventDefault();
    const name = el.inputName.value.trim();
    if (!name) {
      showPrejoinError('表示名を入力してください。');
      return;
    }
    await joinRoom(name);
  });

  el.btnMic.addEventListener('click', async () => {
    const lp = state.room?.localParticipant;
    if (!lp) return;
    try {
      await lp.setMicrophoneEnabled(!lp.isMicrophoneEnabled);
      syncCallControls();
      syncParticipants();
    } catch {
      // Ignore permission failure.
    }
  });

  el.btnCam.addEventListener('click', async () => {
    const lp = state.room?.localParticipant;
    if (!lp) return;
    try {
      await lp.setCameraEnabled(!lp.isCameraEnabled);
      syncCallControls();
      syncParticipants();
    } catch {
      // Ignore permission failure.
    }
  });

  el.btnScreen.addEventListener('click', async () => {
    const lp = state.room?.localParticipant;
    if (!lp) return;
    try {
      await lp.setScreenShareEnabled(!lp.isScreenShareEnabled);
      syncCallControls();
      syncParticipants();
    } catch {
      // User cancelled screen picker.
    }
  });

  el.btnDevices.addEventListener('click', () => toggleSidePanel('devices'));
  el.btnCloseDevices.addEventListener('click', () => toggleSidePanel('none'));

  el.btnChat.addEventListener('click', () => toggleSidePanel('chat'));
  el.btnCloseChat.addEventListener('click', () => toggleSidePanel('none'));

  el.btnEnableAudio.addEventListener('click', async () => {
    if (!state.room) return;
    await state.room.startAudio();
    el.btnEnableAudio.hidden = state.room.canPlaybackAudio;
  });

  el.btnLeave.addEventListener('click', async () => {
    if (state.room) {
      await state.room.disconnect();
    }
  });

  el.chatForm.addEventListener('submit', async (event) => {
    event.preventDefault();
    const text = el.chatInput.value.trim();
    if (!text || !state.room) return;
    const lp = state.room.localParticipant;
    try {
      const payload = textEncoder.encode(JSON.stringify({ text }));
      await lp.publishData(payload, { reliable: true, topic: CHAT_TOPIC });
      appendChatMessage(lp.name || lp.identity, text, true);
      el.chatInput.value = '';
    } catch {
      // Ignore send failure when disconnected.
    }
  });

  if (navigator.mediaDevices?.addEventListener) {
    navigator.mediaDevices.addEventListener('devicechange', refreshDeviceLists);
  }

  window.addEventListener('beforeunload', () => {
    stopPreview();
    if (state.room) {
      state.room.disconnect();
    }
  });

  loadRoom();
})();
