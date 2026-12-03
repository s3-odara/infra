(() => {
  'use strict';

  const LK = window.LivekitClient;
  const SVG_NS = 'http://www.w3.org/2000/svg';
  const CHAT_TOPIC = 'chat';
  const MAX_CHAT_MESSAGES = 200;
  const DEVICE_LABELS = {
    audioinput: 'マイク',
    videoinput: 'カメラ',
    audiooutput: 'スピーカー',
  };
  const AUDIO_PROCESSING_OPTIONS = [
    ['echoCancellation', 'エコー除去'],
    ['noiseSuppression', 'ノイズ抑制'],
    ['autoGainControl', '自動音量調整 (AGC)'],
  ];
  const textEncoder = new TextEncoder();
  const textDecoder = new TextDecoder();

  const $ = (id) => document.getElementById(id);
  const el = {
    app: $('app'),
    viewStatus: $('view-status'),
    statusTitle: $('status-title'),
    statusMessage: $('status-message'),
    statusActions: $('status-actions'),
    btnRetry: $('btn-retry'),

    viewPrejoin: $('view-prejoin'),
    prejoinRoomName: $('prejoin-room-name'),
    previewVideo: $('preview-video'),
    previewPlaceholder: $('preview-placeholder'),
    btnPrejoinMic: $('btn-prejoin-mic'),
    btnPrejoinCam: $('btn-prejoin-cam'),
    btnPrejoinSpeaker: $('btn-prejoin-speaker'),
    prejoinForm: $('prejoin-form'),
    inputName: $('input-name'),
    prejoinError: $('prejoin-error'),
    btnJoin: $('btn-join'),

    viewCall: $('view-call'),
    callRoomName: $('call-room-name'),
    callParticipantCount: $('call-participant-count'),
    callConnState: $('call-conn-state'),
    audioBanner: $('audio-banner'),
    e2eeBanner: $('e2ee-banner'),
    btnEnableAudio: $('btn-enable-audio'),
    screenshareGrid: $('screenshare-grid'),
    participantGrid: $('participant-grid'),

    chatPanel: $('chat-panel'),
    btnCloseChat: $('btn-close-chat'),
    chatMessages: $('chat-messages'),
    chatForm: $('chat-form'),
    chatInput: $('chat-input'),
    chatUnread: $('chat-unread'),

    btnMic: $('btn-mic'),
    btnCam: $('btn-cam'),
    btnSpeaker: $('btn-speaker'),
    btnScreen: $('btn-screen'),
    btnChat: $('btn-chat'),
    btnLeave: $('btn-leave'),
    deviceMenu: $('device-menu'),
    audioSink: $('audio-sink'),
  };

  const caretButtons = Array.from(document.querySelectorAll('[data-device-kind]'));
  const supportsSpeakerSelection =
    typeof AudioContext !== 'undefined' && 'setSinkId' in AudioContext.prototype;

  if (!supportsSpeakerSelection) {
    for (const btn of caretButtons) {
      if (btn.dataset.deviceKind === 'audiooutput') {
        btn.hidden = true;
      }
    }
  }

  const state = {
    roomId: null,
    passphrase: '',
    roomName: '',
    prejoinMic: true,
    prejoinCam: false,
    speakerMuted: false,
    audioProcessing: {
      echoCancellation: true,
      noiseSuppression: true,
      autoGainControl: true,
    },
    devices: { audioinput: [], videoinput: [], audiooutput: [] },
    selectedDevices: { audioinput: '', videoinput: '', audiooutput: '' },
    deniedMedia: new Set(),
    menuAnchor: null,
    menuRequestId: 0,
    reclickAnchor: null,
    previewStream: null,
    room: null,
    e2eeWorker: null,
    unreadCount: 0,
    activeSpeakers: new Set(),
    participantVolumes: new Map(),
    cameraTiles: new Map(),
    screenTiles: new Map(),
    remoteAudioElements: new Map(),
  };

  function getAudioCaptureOptions() {
    return {
      ...state.audioProcessing,
      ...(state.selectedDevices.audioinput ? { deviceId: state.selectedDevices.audioinput } : {}),
    };
  }

  function applyAudioProcessing() {
    if (!state.room) return;
    const opts = getAudioCaptureOptions();
    Object.assign(state.room.options.audioCaptureDefaults, opts);
    const micTrack = state.room.localParticipant.getTrackPublication(LK.Track.Source.Microphone)?.track;
    micTrack?.restartTrack?.(opts).catch(() => {});
  }

  function setMediaButton(button, { icon, pressed, label, state: visualState = '' }) {
    button.querySelector('use')?.setAttribute('href', `#${icon}`);
    button.setAttribute('aria-pressed', String(pressed));
    button.setAttribute('aria-label', label);
    button.title = label;
    if (visualState) {
      button.dataset.state = visualState;
    } else {
      delete button.dataset.state;
    }
  }

  function syncMediaPair(micBtn, camBtn, micOn, camOn) {
    setMediaButton(micBtn, {
      icon: micOn ? 'icon-mic' : 'icon-mic-off',
      pressed: micOn,
      label: micOn ? 'マイクをミュート' : 'マイクをオンにする',
      state: micOn ? '' : 'off',
    });
    setMediaButton(camBtn, {
      icon: camOn ? 'icon-cam' : 'icon-cam-off',
      pressed: camOn,
      label: camOn ? 'カメラをオフにする' : 'カメラをオンにする',
      state: camOn ? '' : 'off',
    });
  }

  function parseRoute() {
    const match = /^\/r\/([A-Za-z0-9_-]{16,64})\/?$/.exec(window.location.pathname);
    state.roomId = match ? match[1] : null;
    state.passphrase = window.location.hash ? window.location.hash.slice(1) : '';
  }

  function showView(name) {
    closeDeviceMenu();
    el.viewStatus.hidden = name !== 'status';
    el.viewPrejoin.hidden = name !== 'prejoin';
    el.viewCall.hidden = name !== 'call';
    el.app.classList.toggle('in-call', name === 'call');
  }

  function showStatus(title, message, canRetry = false, retryLabel = '再確認') {
    stopPreview();
    el.statusTitle.textContent = title;
    el.statusMessage.textContent = message;
    el.statusMessage.hidden = !message;
    el.btnRetry.textContent = retryLabel;
    el.statusActions.hidden = !canRetry;
    showView('status');
  }

  function showPrejoinError(msg) {
    el.prejoinError.hidden = !msg;
    el.prejoinError.textContent = msg || '';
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

  async function requestMediaPermission(kind) {
    if (!navigator.mediaDevices?.getUserMedia) return false;
    const mediaKey = kind === 'videoinput' ? 'video' : 'audio';
    try {
      const stream = await navigator.mediaDevices.getUserMedia({ [mediaKey]: true });
      for (const track of stream.getTracks()) {
        track.stop();
      }
      state.deniedMedia.delete(mediaKey);
      await refreshDeviceLists();
      return true;
    } catch {
      state.deniedMedia.add(mediaKey);
      await refreshDeviceLists();
      return false;
    }
  }

  async function updatePreviewCamera() {
    stopPreview();
    if (!state.prejoinCam || !navigator.mediaDevices?.getUserMedia) return;
    try {
      const camId = state.selectedDevices.videoinput;
      const stream = await navigator.mediaDevices.getUserMedia({
        video: camId ? { deviceId: { exact: camId } } : true,
        audio: false,
      });
      state.deniedMedia.delete('video');
      state.previewStream = stream;
      el.previewVideo.srcObject = stream;
      el.previewPlaceholder.hidden = true;
      await refreshDeviceLists();
    } catch {
      state.deniedMedia.add('video');
      state.prejoinCam = false;
      syncPrejoinButtons();
      showPrejoinError('カメラの起動に失敗しました。権限を確認してください。');
    }
  }

  function syncSpeakerButtons() {
    const blocked = Boolean(state.room && !state.room.canPlaybackAudio);
    el.audioBanner.hidden = !blocked;
    const muted = state.speakerMuted;
    const normal = {
      icon: muted ? 'icon-speaker-off' : 'icon-speaker',
      pressed: !muted,
      label: muted ? 'スピーカーをオンにする' : 'スピーカーをミュート',
      state: muted ? 'off' : '',
    };
    setMediaButton(el.btnPrejoinSpeaker, normal);
    setMediaButton(
      el.btnSpeaker,
      blocked
        ? {
            icon: 'icon-speaker-off',
            pressed: false,
            label: '音声の自動再生が無効です（クリックして有効化）',
            state: 'warn',
          }
        : normal,
    );
  }

  function syncPrejoinButtons() {
    syncMediaPair(el.btnPrejoinMic, el.btnPrejoinCam, state.prejoinMic, state.prejoinCam);
    syncSpeakerButtons();
  }

  function updateCaretTooltips() {
    for (const btn of caretButtons) {
      const kind = btn.dataset.deviceKind;
      const list = state.devices[kind] || [];
      const selected = list.find((d) => d.deviceId === state.selectedDevices[kind]);
      const name = selected?.label ? `: ${selected.label}` : '';
      btn.title = `${DEVICE_LABELS[kind]}を選択${name}`;
    }
  }

  async function refreshDeviceLists() {
    if (!navigator.mediaDevices?.enumerateDevices) return;
    try {
      const allDevices = await navigator.mediaDevices.enumerateDevices();
      for (const kind of Object.keys(DEVICE_LABELS)) {
        if (kind === 'audiooutput' && !supportsSpeakerSelection) continue;
        const list = allDevices.filter((d) => d.kind === kind);
        state.devices[kind] = list;
        if (!list.some((d) => d.deviceId === state.selectedDevices[kind])) {
          state.selectedDevices[kind] = list[0]?.deviceId || '';
        }
      }
      updateCaretTooltips();
    } catch {
      // Ignore enumeration errors before permissions are granted.
    }
  }

  async function applyDeviceSelection(kind, deviceId) {
    state.selectedDevices[kind] = deviceId;
    updateCaretTooltips();
    if (!state.room) {
      if (kind === 'videoinput' && state.prejoinCam) {
        await updatePreviewCamera();
      }
      return;
    }
    if (!deviceId) return;
    await state.room.switchActiveDevice(kind, deviceId).catch(() => {});
  }

  function positionMenu(anchorBtn) {
    const anchorRect = anchorBtn.getBoundingClientRect();
    const splitRect = anchorBtn.closest('.split-btn')?.getBoundingClientRect() || anchorRect;
    const menuRect = el.deviceMenu.getBoundingClientRect();
    const top =
      anchorRect.top - menuRect.height - 8 >= 8
        ? anchorRect.top - menuRect.height - 8
        : anchorRect.bottom + 8;
    const left = Math.max(8, Math.min(splitRect.left, window.innerWidth - menuRect.width - 8));
    el.deviceMenu.style.top = `${top}px`;
    el.deviceMenu.style.left = `${left}px`;
  }

  function closeDeviceMenu() {
    state.menuRequestId += 1;
    if (el.deviceMenu.matches(':popover-open')) {
      el.deviceMenu.hidePopover();
    }
  }

  function bindPopoverTrigger(btn, onOpen) {
    btn.addEventListener('pointerdown', () => {
      state.reclickAnchor =
        state.menuAnchor === btn && el.deviceMenu.matches(':popover-open') ? btn : null;
    });
    btn.addEventListener('click', () => {
      const wasReclick = state.reclickAnchor === btn;
      state.reclickAnchor = null;
      if (!wasReclick) onOpen();
    });
  }

  function showPopoverMenu(anchorBtn, { role = 'menu', focusTarget = null } = {}) {
    el.deviceMenu.setAttribute('role', role);
    state.menuAnchor = anchorBtn;
    anchorBtn.setAttribute('aria-expanded', 'true');
    el.deviceMenu.showPopover();
    positionMenu(anchorBtn);
    focusTarget?.focus();
  }

  function createMenuItem({ role, checked, label, onClick }) {
    const item = document.createElement('button');
    item.type = 'button';
    item.className = 'device-menu-item';
    item.setAttribute('role', role);
    item.setAttribute('aria-checked', String(checked));
    item.textContent = label;
    item.addEventListener('click', () => onClick(item));
    return item;
  }

  async function openDeviceMenu(kind, anchorBtn) {
    if (state.menuAnchor === anchorBtn && el.deviceMenu.matches(':popover-open')) {
      closeDeviceMenu();
      return;
    }
    closeDeviceMenu();
    const reqId = ++state.menuRequestId;

    const mediaKey = kind === 'videoinput' ? 'video' : 'audio';
    if (!(state.devices[kind] || []).some((d) => d.label) && !state.deniedMedia.has(mediaKey)) {
      await requestMediaPermission(kind);
    } else {
      await refreshDeviceLists();
    }

    if (reqId !== state.menuRequestId || !anchorBtn.isConnected || anchorBtn.closest('[hidden]')) {
      return;
    }

    const list = state.devices[kind] || [];
    el.deviceMenu.replaceChildren();
    let selectedItem = null;
    if (list.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'device-menu-empty';
      empty.textContent = 'デバイスが見つかりません';
      el.deviceMenu.appendChild(empty);
    } else {
      list.forEach((device, idx) => {
        const isSelected = device.deviceId === state.selectedDevices[kind];
        const item = createMenuItem({
          role: 'menuitemradio',
          checked: isSelected,
          label: device.label || `${DEVICE_LABELS[kind]} ${idx + 1}`,
          onClick: () => {
            applyDeviceSelection(kind, device.deviceId);
            closeDeviceMenu();
          },
        });
        if (isSelected) selectedItem = item;
        el.deviceMenu.appendChild(item);
      });
    }

    if (kind === 'audioinput') {
      const sep = document.createElement('div');
      sep.className = 'device-menu-sep';
      sep.setAttribute('role', 'separator');
      el.deviceMenu.appendChild(sep);

      for (const [key, label] of AUDIO_PROCESSING_OPTIONS) {
        el.deviceMenu.appendChild(
          createMenuItem({
            role: 'menuitemcheckbox',
            checked: state.audioProcessing[key],
            label,
            onClick: (item) => {
              state.audioProcessing[key] = !state.audioProcessing[key];
              item.setAttribute('aria-checked', String(state.audioProcessing[key]));
              applyAudioProcessing();
            },
          }),
        );
      }
    }

    showPopoverMenu(anchorBtn, {
      role: 'menu',
      focusTarget: selectedItem || el.deviceMenu.querySelector('.device-menu-item'),
    });
  }

  function getParticipantVolume(identity) {
    return state.participantVolumes.get(identity) ?? 1;
  }

  function getEffectiveVolume(identity) {
    return state.speakerMuted ? 0 : getParticipantVolume(identity);
  }

  function syncTileVolumeButton(entry, identity) {
    if (!entry?.volBtn) return;
    const vol = getParticipantVolume(identity);
    const muted = vol === 0;
    entry.volBtn.dataset.muted = String(muted);
    entry.volBtn.querySelector('use')?.setAttribute('href', muted ? '#icon-speaker-off' : '#icon-speaker');
    entry.volBtn.title = `音量: ${Math.round(vol * 100)}%`;
  }

  function openVolumeMenu(identity, displayName, anchorBtn) {
    if (state.menuAnchor === anchorBtn && el.deviceMenu.matches(':popover-open')) {
      closeDeviceMenu();
      return;
    }
    closeDeviceMenu();

    const pct = Math.round(getParticipantVolume(identity) * 100);
    const box = document.createElement('div');
    box.className = 'volume-control';

    const header = document.createElement('div');
    header.className = 'volume-header';
    const nameEl = document.createElement('span');
    nameEl.textContent = `${displayName} の音量`;
    const valEl = document.createElement('span');
    valEl.textContent = `${pct}%`;
    header.append(nameEl, valEl);

    const slider = document.createElement('input');
    slider.type = 'range';
    slider.className = 'volume-slider';
    slider.min = '0';
    slider.max = '200';
    slider.step = '5';
    slider.value = String(pct);
    slider.setAttribute('aria-label', `${displayName} の音量`);
    slider.addEventListener('input', () => {
      const nextPct = Number(slider.value);
      valEl.textContent = `${nextPct}%`;
      state.participantVolumes.set(identity, nextPct / 100);
      syncRemoteAudioVolumes(identity);
      syncTileVolumeButton(state.cameraTiles.get(identity), identity);
    });

    box.append(header, slider);
    el.deviceMenu.replaceChildren(box);
    showPopoverMenu(anchorBtn, { role: 'dialog', focusTarget: slider });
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
      state.prejoinMic = true;
      state.prejoinCam = false;
      syncPrejoinButtons();
      showPrejoinError('');
      showView('prejoin');

      const granted = await requestMediaPermission('audioinput');
      if (!granted && state.prejoinMic && !state.room && !el.viewPrejoin.hidden) {
        state.prejoinMic = false;
        syncPrejoinButtons();
        showPrejoinError('マイクの権限が許可されなかったためオフにしました。');
      }
    } catch {
      showStatus('接続エラー', 'サーバーと通信できませんでした。', true);
    }
  }

  function initialOf(name) {
    return Array.from((name || '?').trim())[0]?.toUpperCase() || '?';
  }

  function createIconSvg(iconId, className = 'icon-sm') {
    const svg = document.createElementNS(SVG_NS, 'svg');
    svg.setAttribute('class', className);
    svg.setAttribute('aria-hidden', 'true');
    const use = document.createElementNS(SVG_NS, 'use');
    use.setAttribute('href', `#${iconId}`);
    svg.appendChild(use);
    return svg;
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
    mutedEl.setAttribute('aria-label', 'ミュート');
    mutedEl.appendChild(createIconSvg('icon-mic-off'));
    mutedEl.hidden = true;
    labelEl.append(nameEl, mutedEl);

    root.append(avatarEl, labelEl);
    let volBtn = null;
    if (!isLocal && !isScreen) {
      volBtn = document.createElement('button');
      volBtn.type = 'button';
      volBtn.className = 'tile-vol-btn';
      volBtn.setAttribute('aria-haspopup', 'dialog');
      volBtn.setAttribute('aria-expanded', 'false');
      volBtn.setAttribute('aria-label', '音量を調整');
      volBtn.appendChild(createIconSvg('icon-speaker'));
      root.appendChild(volBtn);
    }

    return {
      root,
      avatarEl,
      labelEl,
      nameEl,
      mutedEl,
      volBtn,
      displayName: '',
      videoEl: null,
      attachedTrack: null,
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
    if (entry.volBtn && state.menuAnchor === entry.volBtn) {
      closeDeviceMenu();
    }
    detachTileTrack(entry);
    entry.root.remove();
    map.delete(identity);
  }

  function syncTile(map, container, participant, videoTrack, isScreen) {
    const isLocal = participant === state.room?.localParticipant;
    let entry = map.get(participant.identity);
    if (!entry) {
      entry = createTileEntry(isLocal, isScreen);
      if (entry.volBtn) {
        const id = participant.identity;
        const openVol = () => openVolumeMenu(id, entry.displayName, entry.volBtn);
        bindPopoverTrigger(entry.volBtn, openVol);
        entry.root.addEventListener('contextmenu', (event) => {
          event.preventDefault();
          openVol();
        });
      }
      map.set(participant.identity, entry);
      container.appendChild(entry.root);
    }

    const displayName = participant.name || participant.identity;
    entry.displayName = displayName;
    entry.nameEl.textContent = isScreen
      ? `${displayName} の画面`
      : isLocal
        ? `${displayName} (自分)`
        : displayName;
    entry.avatarEl.textContent = initialOf(displayName);
    syncTileVolumeButton(entry, participant.identity);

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
        if (isLocal) video.muted = true;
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
      if (!activeIds.has(id)) removeTile(state.cameraTiles, id);
    }
    for (const id of Array.from(state.screenTiles.keys())) {
      if (!activeScreenIds.has(id)) removeTile(state.screenTiles, id);
    }
    el.screenshareGrid.hidden = state.screenTiles.size === 0;
  }

  function updateSpeakingIndicators() {
    for (const [identity, entry] of state.cameraTiles.entries()) {
      entry.root.classList.toggle('is-speaking', state.activeSpeakers.has(identity));
    }
  }

  function syncRemoteAudioVolumes(targetIdentity = null) {
    for (const { identity, track } of state.remoteAudioElements.values()) {
      if (targetIdentity && identity !== targetIdentity) continue;
      track.setVolume(getEffectiveVolume(identity));
    }
  }

  function attachRemoteAudio(track, publication, identity) {
    if (track.kind !== LK.Track.Kind.Audio) return;
    detachRemoteAudio(publication.trackSid);
    const audioEl = track.attach();
    audioEl.autoplay = true;
    el.audioSink.appendChild(audioEl);
    state.remoteAudioElements.set(publication.trackSid, { identity, track, audioEl });
    track.setVolume(getEffectiveVolume(identity));
  }

  function detachRemoteAudio(trackSid) {
    const existing = state.remoteAudioElements.get(trackSid);
    if (!existing) return;
    existing.track.detach(existing.audioEl);
    existing.audioEl.remove();
    state.remoteAudioElements.delete(trackSid);
  }

  async function enableAudioPlayback() {
    if (!state.room) return;
    await state.room.startAudio().catch(() => {});
    state.speakerMuted = false;
    syncRemoteAudioVolumes();
    syncSpeakerButtons();
  }

  function toggleSpeaker() {
    if (state.room && !state.room.canPlaybackAudio) {
      enableAudioPlayback();
      return;
    }
    state.speakerMuted = !state.speakerMuted;
    syncRemoteAudioVolumes();
    syncSpeakerButtons();
  }

  function syncCallControls() {
    const lp = state.room?.localParticipant;
    if (!lp) return;
    syncMediaPair(el.btnMic, el.btnCam, lp.isMicrophoneEnabled, lp.isCameraEnabled);
    setMediaButton(el.btnScreen, {
      icon: 'icon-screen',
      pressed: lp.isScreenShareEnabled,
      label: lp.isScreenShareEnabled ? '画面共有を停止' : '画面共有',
      state: lp.isScreenShareEnabled ? 'active' : '',
    });
    syncSpeakerButtons();
  }

  function updateChatUnread(count) {
    state.unreadCount = count;
    el.chatUnread.textContent = String(count);
    el.chatUnread.hidden = count === 0;
    const label = count > 0 ? `チャット（${count}件の未読）` : 'チャット';
    el.btnChat.setAttribute('aria-label', label);
    el.btnChat.title = label;
  }

  function toggleChatPanel(open = el.chatPanel.hidden) {
    el.chatPanel.hidden = !open;
    el.btnChat.setAttribute('aria-pressed', String(open));
    if (open) {
      el.btnChat.dataset.state = 'active';
      updateChatUnread(0);
      el.chatInput.focus();
    } else {
      delete el.btnChat.dataset.state;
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
      updateChatUnread(state.unreadCount + 1);
    }
  }

  function cleanupCall() {
    closeDeviceMenu();
    for (const trackSid of Array.from(state.remoteAudioElements.keys())) {
      detachRemoteAudio(trackSid);
    }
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
    state.participantVolumes.clear();
    state.speakerMuted = false;
    updateChatUnread(0);
    el.chatMessages.replaceChildren();
    toggleChatPanel(false);
    el.audioBanner.hidden = true;
    el.e2eeBanner.hidden = true;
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
      closeDeviceMenu();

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
        webAudioMix: true,
        audioCaptureDefaults: getAudioCaptureOptions(),
        videoCaptureDefaults: state.selectedDevices.videoinput
          ? { deviceId: state.selectedDevices.videoinput }
          : undefined,
        encryption: { keyProvider, worker: state.e2eeWorker },
      });
      state.room = room;

      await keyProvider.setKey(state.passphrase);
      await room.setE2EEEnabled(true);

      const syncAll = () => {
        syncCallControls();
        syncParticipants();
      };
      room.on(LK.RoomEvent.ParticipantConnected, syncParticipants);
      room.on(LK.RoomEvent.ParticipantDisconnected, (participant) => {
        for (const pub of participant.audioTrackPublications.values()) {
          detachRemoteAudio(pub.trackSid);
        }
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackSubscribed, (track, publication, participant) => {
        if (track.kind === LK.Track.Kind.Audio) {
          attachRemoteAudio(track, publication, participant.identity);
        }
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackUnsubscribed, (track, publication) => {
        if (track.kind === LK.Track.Kind.Audio) detachRemoteAudio(publication.trackSid);
        syncParticipants();
      });
      room.on(LK.RoomEvent.TrackMuted, syncAll);
      room.on(LK.RoomEvent.TrackUnmuted, syncAll);
      room.on(LK.RoomEvent.LocalTrackPublished, syncAll);
      room.on(LK.RoomEvent.LocalTrackUnpublished, syncAll);
      room.on(LK.RoomEvent.ActiveSpeakersChanged, (speakers) => {
        state.activeSpeakers = new Set(speakers.map((p) => p.identity));
        updateSpeakingIndicators();
      });
      room.on(LK.RoomEvent.AudioPlaybackStatusChanged, syncSpeakerButtons);
      room.on(LK.RoomEvent.EncryptionError, () => {
        el.e2eeBanner.hidden = false;
      });
      room.on(LK.RoomEvent.ConnectionStateChanged, (connState) => {
        const reconnecting = connState === LK.ConnectionState.Reconnecting;
        el.callConnState.textContent = reconnecting ? '再接続中...' : '';
        el.callConnState.hidden = !reconnecting;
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
        showStatus('通話から退出しました', '', true, '再参加');
      });

      await room.connect(serverUrl, token);

      if (supportsSpeakerSelection && state.selectedDevices.audiooutput) {
        room.switchActiveDevice('audiooutput', state.selectedDevices.audiooutput).catch(() => {});
      }
      if (state.prejoinMic) {
        await room.localParticipant.setMicrophoneEnabled(true).catch(() => {});
      }
      if (state.prejoinCam) {
        await room.localParticipant.setCameraEnabled(true).catch(() => {});
      }

      sessionStorage.setItem('meet_display_name', displayName);
      showView('call');
      syncAll();
      await refreshDeviceLists();
    } catch (err) {
      cleanupCall();
      syncPrejoinButtons();
      showPrejoinError(err instanceof Error ? err.message : '接続に失敗しました。');
      showView('prejoin');
    } finally {
      el.btnJoin.disabled = false;
      el.btnJoin.textContent = '通話に参加';
    }
  }

  // Event listeners
  el.btnRetry.addEventListener('click', loadRoom);

  el.btnPrejoinMic.addEventListener('click', async () => {
    showPrejoinError('');
    if (state.prejoinMic) {
      state.prejoinMic = false;
      syncPrejoinButtons();
      return;
    }
    const granted = await requestMediaPermission('audioinput');
    if (granted) {
      state.prejoinMic = true;
    } else {
      showPrejoinError('マイクの起動に失敗しました。権限を確認してください。');
    }
    syncPrejoinButtons();
  });

  el.btnPrejoinCam.addEventListener('click', async () => {
    showPrejoinError('');
    state.prejoinCam = !state.prejoinCam;
    syncPrejoinButtons();
    await updatePreviewCamera();
  });

  el.btnPrejoinSpeaker.addEventListener('click', toggleSpeaker);
  el.btnSpeaker.addEventListener('click', toggleSpeaker);
  el.btnEnableAudio.addEventListener('click', enableAudioPlayback);

  for (const btn of caretButtons) {
    bindPopoverTrigger(btn, () => openDeviceMenu(btn.dataset.deviceKind, btn));
  }

  let restoreFocusTo = null;
  el.deviceMenu.addEventListener('beforetoggle', (event) => {
    if (event.newState === 'closed' && el.deviceMenu.contains(document.activeElement)) {
      restoreFocusTo = state.menuAnchor;
    }
  });
  el.deviceMenu.addEventListener('toggle', (event) => {
    if (event.newState !== 'closed') return;
    el.deviceMenu.replaceChildren();
    if (state.menuAnchor) {
      state.menuAnchor.setAttribute('aria-expanded', 'false');
      state.menuAnchor = null;
    }
    if (restoreFocusTo?.isConnected && !restoreFocusTo.closest('[hidden]')) {
      restoreFocusTo.focus();
    }
    restoreFocusTo = null;
  });

  window.addEventListener('resize', closeDeviceMenu);
  window.addEventListener(
    'scroll',
    (event) => {
      if (event.target !== el.deviceMenu) closeDeviceMenu();
    },
    true,
  );

  el.prejoinForm.addEventListener('submit', async (event) => {
    event.preventDefault();
    const name = el.inputName.value.trim();
    if (!name) {
      showPrejoinError('表示名を入力してください。');
      return;
    }
    await joinRoom(name);
  });

  async function toggleLocalTrack(action, refreshDevices = false) {
    const lp = state.room?.localParticipant;
    if (!lp) return;
    await action(lp).catch(() => {});
    syncCallControls();
    syncParticipants();
    if (refreshDevices) await refreshDeviceLists();
  }

  el.btnMic.addEventListener('click', () =>
    toggleLocalTrack((lp) => lp.setMicrophoneEnabled(!lp.isMicrophoneEnabled), true),
  );
  el.btnCam.addEventListener('click', () =>
    toggleLocalTrack((lp) => lp.setCameraEnabled(!lp.isCameraEnabled), true),
  );
  el.btnScreen.addEventListener('click', () =>
    toggleLocalTrack((lp) => lp.setScreenShareEnabled(!lp.isScreenShareEnabled)),
  );

  el.btnChat.addEventListener('click', () => toggleChatPanel());
  el.btnCloseChat.addEventListener('click', () => toggleChatPanel(false));

  el.btnLeave.addEventListener('click', () => {
    state.room?.disconnect();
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

  navigator.mediaDevices?.addEventListener?.('devicechange', refreshDeviceLists);

  window.addEventListener('beforeunload', () => {
    stopPreview();
    state.room?.disconnect();
  });

  loadRoom();
})();
