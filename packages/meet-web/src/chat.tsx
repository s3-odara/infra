import { Participant, Room, RoomEvent } from 'livekit-client';
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'preact/hooks';

const CHAT_TOPIC = 'chat';
const MAX_CHAT_MESSAGES = 200;
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

function isIOSDevice(): boolean {
  const { userAgent, maxTouchPoints } = navigator;
  return (
    /iPhone|iPad|iPod/.test(userAgent) || (userAgent.includes('Macintosh') && maxTouchPoints > 1)
  );
}

export interface ChatMessage {
  id: number;
  sender: string;
  text: string;
  time: string;
  isSelf: boolean;
}

export function useChat(room: Room, open: boolean) {
  const [messages, setMessages] = useState<ChatMessage[]>([]);
  const [unreadCount, setUnreadCount] = useState(0);
  const [draft, setDraft] = useState('');
  const openRef = useRef(open);
  openRef.current = open;
  const msgIdRef = useRef(0);
  const sendingRef = useRef(false);

  const append = useCallback((sender: string, text: string, isSelf: boolean) => {
    const time = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    setMessages((prev) =>
      [...prev, { id: ++msgIdRef.current, sender, text, time, isSelf }].slice(-MAX_CHAT_MESSAGES),
    );
    if (!isSelf && !openRef.current) {
      setUnreadCount((c) => c + 1);
    }
  }, []);

  useEffect(() => {
    const onData = (
      payload: Uint8Array,
      participant?: Participant,
      _kind?: unknown,
      topic?: string,
    ) => {
      if (topic !== CHAT_TOPIC) return;
      try {
        const parsed = JSON.parse(textDecoder.decode(payload)) as { text?: unknown };
        if (typeof parsed?.text === 'string' && parsed.text.trim()) {
          const sender = participant?.name || participant?.identity || '参加者';
          append(sender, parsed.text.slice(0, 1000), false);
        }
      } catch {
        // Ignore malformed chat payload.
      }
    };
    room.on(RoomEvent.DataReceived, onData);
    return () => {
      room.off(RoomEvent.DataReceived, onData);
    };
  }, [room, append]);

  useEffect(() => {
    if (open) setUnreadCount(0);
  }, [open]);

  const send = useCallback(async (): Promise<boolean> => {
    const trimmed = draft.trim();
    if (!trimmed || sendingRef.current) return false;
    sendingRef.current = true;
    const lp = room.localParticipant;
    try {
      const payload = textEncoder.encode(JSON.stringify({ text: trimmed }));
      await lp.publishData(payload, { reliable: true, topic: CHAT_TOPIC });
      append(lp.name || lp.identity, trimmed, true);
      setDraft('');
      return true;
    } catch {
      return false;
    } finally {
      sendingRef.current = false;
    }
  }, [room, draft, append]);

  return { messages, unreadCount, draft, setDraft, send };
}

export function ChatPanel({
  messages,
  draft,
  onDraftChange,
  onSend,
  onClose,
}: {
  messages: readonly ChatMessage[];
  draft: string;
  onDraftChange: (text: string) => void;
  onSend: () => Promise<boolean>;
  onClose: () => void;
}) {
  const listRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const composingRef = useRef(false);
  const followEndRef = useRef(true);
  const lastMessageIdRef = useRef<number | null>(null);

  useEffect(() => {
    if (window.matchMedia('(pointer: fine)').matches) {
      inputRef.current?.focus();
    }
  }, []);

  useLayoutEffect(() => {
    const list = listRef.current;
    if (!list) return;

    const previousId = lastMessageIdRef.current;
    lastMessageIdRef.current = messages[messages.length - 1]?.id ?? null;
    if (
      previousId === null ||
      followEndRef.current ||
      messages.some((message) => message.id > previousId && message.isSelf)
    ) {
      list.scrollTop = list.scrollHeight;
      followEndRef.current = true;
    }
  }, [messages]);

  useEffect(() => {
    const list = listRef.current;
    if (!list) return;

    const isNearEnd = () => list.scrollHeight - list.clientHeight - list.scrollTop <= 8;
    let height = list.clientHeight;
    followEndRef.current = isNearEnd();

    const onScroll = () => {
      // A resize can also fire a scroll event; keep the pre-resize position until the observer runs.
      if (list.clientHeight === height) followEndRef.current = isNearEnd();
    };
    const observer = new ResizeObserver(() => {
      const nextHeight = list.clientHeight;
      if (nextHeight < height && followEndRef.current) {
        list.scrollTop = list.scrollHeight;
      }
      height = nextHeight;
      followEndRef.current = isNearEnd();
    });

    list.addEventListener('scroll', onScroll, { passive: true });
    observer.observe(list);
    return () => {
      list.removeEventListener('scroll', onScroll);
      observer.disconnect();
    };
  }, []);

  return (
    <aside class="side-panel">
      <header class="side-panel-header">
        <h2>チャット</h2>
        <button type="button" class="btn-icon" aria-label="チャットを閉じる" onClick={onClose}>
          ✕
        </button>
      </header>
      <div ref={listRef} class="chat-messages" aria-live="polite">
        {messages.map((m) => (
          <div key={m.id} class="chat-item">
            <div class="chat-meta">
              <strong>{m.isSelf ? `${m.sender} (自分)` : m.sender}</strong>
              <span>{m.time}</span>
            </div>
            <p class="chat-text">{m.text}</p>
          </div>
        ))}
      </div>
      <form
        class="chat-form"
        onSubmit={(e) => {
          e.preventDefault();
          if (composingRef.current) return;
          void onSend();
        }}
      >
        <input
          ref={inputRef}
          type="text"
          maxLength={1000}
          autoComplete="off"
          enterKeyHint="send"
          placeholder="メッセージを入力..."
          value={draft}
          onCompositionStart={() => {
            composingRef.current = true;
          }}
          onCompositionEnd={() => {
            composingRef.current = false;
          }}
          onInput={(e) => onDraftChange(e.currentTarget.value)}
        />
        <button
          type="submit"
          class="btn btn-primary"
          onPointerDown={(e) => {
            if (
              e.pointerType === 'touch' &&
              inputRef.current === document.activeElement &&
              !isIOSDevice()
            ) {
              e.preventDefault();
            }
          }}
          onMouseDown={(e) => {
            // iOS WebKit can lose editing focus despite a canceled pointerdown.
            if (e.button === 0 && inputRef.current === document.activeElement && isIOSDevice()) {
              e.preventDefault();
            }
          }}
        >
          送信
        </button>
      </form>
    </aside>
  );
}
