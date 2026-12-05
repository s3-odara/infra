import type { ComponentChildren } from 'preact';
import {
  AUDIO_PROCESSING_OPTIONS,
  DEVICE_LABELS,
  supportsSpeakerSelection,
  useDevices,
} from './devices';
import { AnchoredPopover, usePopover } from './popover';

export type IconId =
  | 'icon-mic'
  | 'icon-mic-off'
  | 'icon-cam'
  | 'icon-cam-off'
  | 'icon-speaker'
  | 'icon-speaker-off'
  | 'icon-screen'
  | 'icon-chat'
  | 'icon-leave'
  | 'icon-chevron';

export function Icon({ id, small }: { id: IconId; small?: boolean }) {
  return (
    <svg class={small ? 'icon-sm' : 'icon'} aria-hidden="true">
      <use href={`#${id}`} />
    </svg>
  );
}

export interface MediaButtonProps {
  icon: IconId;
  label: string;
  pressed?: boolean;
  visualState?: 'off' | 'active' | 'warn';
  danger?: boolean;
  disabled?: boolean;
  onClick: () => void;
  children?: ComponentChildren;
}

export function MediaButton({
  icon,
  label,
  pressed,
  visualState,
  danger,
  disabled,
  onClick,
  children,
}: MediaButtonProps) {
  return (
    <button
      type="button"
      class={`btn ${danger ? 'btn-danger' : 'btn-secondary'} btn-media`}
      aria-pressed={pressed}
      aria-label={label}
      title={label}
      data-state={visualState}
      disabled={disabled}
      onClick={onClick}
    >
      <Icon id={icon} />
      {children}
    </button>
  );
}

function SplitMediaButton({
  deviceKind,
  ...buttonProps
}: Omit<MediaButtonProps, 'danger' | 'children'> & { deviceKind: MediaDeviceKind }) {
  const devices = useDevices();
  const popover = usePopover<HTMLDivElement>({
    onOpen: () => void devices.ensureLabels(deviceKind),
  });

  const showCaret = deviceKind !== 'audiooutput' || supportsSpeakerSelection;
  const list = devices.devices[deviceKind];
  const activeId = devices.selected[deviceKind] || list[0]?.deviceId || '';
  const activeLabel = list.find((d) => d.deviceId === activeId)?.label;
  const title = `${DEVICE_LABELS[deviceKind]}を選択${activeLabel ? `: ${activeLabel}` : ''}`;

  return (
    <div ref={popover.anchorRef} class="split-btn">
      <MediaButton {...buttonProps} />
      {showCaret && (
        <>
          <button
            type="button"
            class="btn btn-secondary btn-caret"
            {...popover.triggerProps}
            aria-haspopup="menu"
            aria-label={title}
            title={title}
            disabled={buttonProps.disabled}
          >
            <Icon id="icon-chevron" small />
          </button>
          <AnchoredPopover popover={popover} role="menu">
            {list.length === 0 ? (
              <div class="device-menu-empty">デバイスが見つかりません</div>
            ) : (
              list.map((device, idx) => (
                <button
                  key={device.deviceId || idx}
                  type="button"
                  class="device-menu-item"
                  role="menuitemradio"
                  aria-checked={device.deviceId === activeId}
                  onClick={() => {
                    devices.selectDevice(deviceKind, device.deviceId);
                    popover.hide();
                  }}
                >
                  {device.label || `${DEVICE_LABELS[deviceKind]} ${idx + 1}`}
                </button>
              ))
            )}
            {deviceKind === 'audioinput' && (
              <>
                <div class="device-menu-sep" role="separator" />
                {AUDIO_PROCESSING_OPTIONS.map(([key, label]) => (
                  <button
                    key={key}
                    type="button"
                    class="device-menu-item"
                    role="menuitemcheckbox"
                    aria-checked={devices.audioProcessing[key]}
                    onClick={() => devices.toggleAudioProcessing(key)}
                  >
                    {label}
                  </button>
                ))}
              </>
            )}
          </AnchoredPopover>
        </>
      )}
    </div>
  );
}

export function MediaControlButtons({
  micOn,
  camOn,
  speakerMuted,
  audioBlocked = false,
  disabled,
  onToggleMic,
  onToggleCam,
  onToggleSpeaker,
}: {
  micOn: boolean;
  camOn: boolean;
  speakerMuted: boolean;
  audioBlocked?: boolean;
  disabled?: boolean;
  onToggleMic: () => void;
  onToggleCam: () => void;
  onToggleSpeaker: () => void;
}) {
  return (
    <>
      <SplitMediaButton
        icon={micOn ? 'icon-mic' : 'icon-mic-off'}
        pressed={micOn}
        label={micOn ? 'マイクをミュート' : 'マイクをオンにする'}
        visualState={micOn ? undefined : 'off'}
        disabled={disabled}
        onClick={onToggleMic}
        deviceKind="audioinput"
      />
      <SplitMediaButton
        icon={camOn ? 'icon-cam' : 'icon-cam-off'}
        pressed={camOn}
        label={camOn ? 'カメラをオフにする' : 'カメラをオンにする'}
        visualState={camOn ? undefined : 'off'}
        disabled={disabled}
        onClick={onToggleCam}
        deviceKind="videoinput"
      />
      <SplitMediaButton
        icon={audioBlocked || speakerMuted ? 'icon-speaker-off' : 'icon-speaker'}
        pressed={!audioBlocked && !speakerMuted}
        label={
          audioBlocked
            ? '音声の自動再生が無効です（クリックして有効化）'
            : speakerMuted
              ? 'スピーカーをオンにする'
              : 'スピーカーをミュート'
        }
        visualState={audioBlocked ? 'warn' : speakerMuted ? 'off' : undefined}
        disabled={disabled}
        onClick={onToggleSpeaker}
        deviceKind="audiooutput"
      />
    </>
  );
}
