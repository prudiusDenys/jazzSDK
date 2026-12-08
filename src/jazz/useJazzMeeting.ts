import {useCallback, useEffect, useRef, useState} from 'react';
import {Alert, Platform} from 'react-native';

import Jazz, {
  DEFAULT_HOST_URL,
  isJazzSupported,
  type JazzConferenceEndedEvent,
  type JazzRoom,
  type JazzTranscriptionEvent,
  type JazzTranscriptionStateEvent,
} from './JazzSdk';
import {exchangeTransportToken} from './jazzAuth';

export type JazzMeetingErrorStage =
  /** Не удалось инициализировать SDK, разобрать ссылку или открыть встречу. */
  | 'join'
  /** Не удалось получить токен (Jazz запросил его, например, по Start). */
  | 'token';

export type UseJazzMeetingOptions = {
  /**
   * Транспортный JWT от вашего бэкенда (подписан ключом SDK). Хук сам
   * обменяет его на токен доступа через `POST /v1/auth/login`.
   *
   * Обязательна. Пустая строка — вход гостем, без авторизации
   * (`/auth/login` не вызывается). Гостя пустит только комната с
   * разрешёнными гостями (`isGuestsOn`).
   */
  getTransportToken: () => Promise<string>;
  /**
   * Имя участника во встрече. Если не передано, Jazz подставит имя,
   * введённое в прошлый раз на его экране входа.
   */
  userName?: string;
  /** Хост Jazz. По умолчанию https://salutejazz.ru */
  hostUrl?: string;
  /** Обработка ошибок. По умолчанию — Alert с текстом ошибки. */
  onError?: (error: Error, stage: JazzMeetingErrorStage) => void;
  /**
   * Фраза транскрибации (расшифровки речи) во встрече. Приходит, пока
   * организатор держит расшифровку включённой. iOS — см. README,
   * «Транскрибация».
   */
  onTranscription?: (event: JazzTranscriptionEvent) => void;
  /**
   * Состояние транскрибации: включена ли (`isOn`), на Android — ещё и что
   * разрешено (`canView` / `canManage`).
   */
  onTranscriptionState?: (event: JazzTranscriptionStateEvent) => void;
  /**
   * Встреча закончилась: пользователь вышел, встречу завершили для всех или
   * его удалили. Приходит один раз на встречу; причину Jazz не сообщает.
   * `wasInConference: false` — Jazz закрылся до входа в саму встречу
   * (на подключении или в зале ожидания).
   */
  onMeetingEnded?: (event: JazzConferenceEndedEvent) => void;
};

export type UseJazzMeetingResult = {
  /**
   * Присоединяется к встрече по ссылке вида https://salutejazz.ru/abc?psw=...
   * При первом вызове инициализирует SDK. Экран входа и саму встречу
   * показывает Jazz.
   */
  joinMeeting: (meetingUrl: string) => Promise<void>;
  /** true, пока идёт инициализация / открытие встречи. */
  busy: boolean;
  /**
   * true, пока открыт Jazz: подключение, зал ожидания или сама встреча.
   * Становится false, когда встреча закончилась (см. `onMeetingEnded`).
   */
  inMeeting: boolean;
  /** false, когда нативный модуль не слинкован (или платформа не iOS/Android). */
  isSupported: boolean;
};

const ALERT_TITLES: Record<JazzMeetingErrorStage, string> = {
  join: 'Не удалось подключиться к встрече',
  token: 'Не удалось получить токен Jazz',
};

function defaultOnError(error: Error, stage: JazzMeetingErrorStage) {
  Alert.alert(ALERT_TITLES[stage], error.message);
}

function toError(e: unknown): Error {
  return e instanceof Error ? e : new Error(String(e));
}

/** iOS: достаёт из ссылки-приглашения комнату, к которой можно присоединиться. */
async function roomFromLink(meetingUrl: string): Promise<JazzRoom> {
  const target = await Jazz.handleUrl(meetingUrl.trim(), 'applink');
  if (
    target.target === 'joinConferenceRoom' ||
    target.target === 'joinWebinar'
  ) {
    return target.room;
  }
  throw new Error(
    `Ссылка не ведёт на встречу (${target.target}): ${meetingUrl}`,
  );
}

/**
 * Кнопка «Online Встреча»: присоединение к уже созданной встрече по ссылке.
 *
 *   const {joinMeeting, busy} = useJazzMeeting({
 *     getTransportToken: () => api.getJazzTransportToken(),
 *   });
 *   <Button title="Online Встреча" onPress={() => joinMeeting(url)} disabled={busy} />
 *
 * Весь UI после нажатия рисует Jazz SDK.
 */
export function useJazzMeeting(
  options: UseJazzMeetingOptions,
): UseJazzMeetingResult {
  // Jazz может запросить токен намного позже открытия экрана — читаем
  // актуальные опции через ref, чтобы не пересоздавать колбэки.
  const optionsRef = useRef(options);
  optionsRef.current = options;

  const [busy, setBusy] = useState(false);
  const [inMeeting, setInMeeting] = useState(false);
  const busyRef = useRef(false);
  // Android SDK запрашивает токен по нескольку раз за один вход — сообщаем
  // об ошибке токена один раз на нажатие, а не Alert на каждый запрос.
  const tokenErrorReportedRef = useRef(false);

  // Транскрибация: подписываемся один раз при монтировании. initialize ждать
  // не нужно: на Android SDK установлен ещё в MainApplication.onCreate, на
  // iOS перехват ставит сам нативный модуль при создании.
  useEffect(() => {
    const stateSub = Jazz.addTranscriptionStateListener(state => {
      optionsRef.current.onTranscriptionState?.(state);
    });
    const textSub = Jazz.addTranscriptionListener(message => {
      optionsRef.current.onTranscription?.(message);
    });
    return () => {
      stateSub?.remove();
      textSub?.remove();
    };
  }, []);

  // Начало и конец встречи. Оба события — из одной фазы конференции, так что
  // inMeeting и onMeetingEnded всегда согласованы.
  useEffect(() => {
    const phaseSub = Jazz.addConferencePhaseListener(({phase}) => {
      if (phase !== 'unknown') {
        setInMeeting(phase !== 'inactive');
      }
    });
    const endedSub = Jazz.addConferenceEndedListener(event => {
      optionsRef.current.onMeetingEnded?.(event);
    });
    return () => {
      phaseSub?.remove();
      endedSub?.remove();
    };
  }, []);

  const reportError = useCallback(
    (e: unknown, stage: JazzMeetingErrorStage) => {
      const onError = optionsRef.current.onError ?? defaultOnError;
      onError(toError(e), stage);
    },
    [],
  );

  const getToken = useCallback(async () => {
    try {
      const transportToken = await optionsRef.current.getTransportToken();
      // Пустой токен — вход гостем: менять нечего, отдаём SDK пустую строку.
      if (!transportToken) {
        return '';
      }
      return await exchangeTransportToken(transportToken);
    } catch (e) {
      if (!tokenErrorReportedRef.current) {
        tokenErrorReportedRef.current = true;
        reportError(e, 'token');
      }
      throw e;
    }
  }, [reportError]);

  const joinMeeting = useCallback(
    async (meetingUrl: string) => {
      // Защита от двойного нажатия, пока Jazz открывает экран.
      if (busyRef.current) {
        return;
      }
      busyRef.current = true;
      tokenErrorReportedRef.current = false;
      setBusy(true);
      try {
        // Инициализируем, если SDK ещё не готов, если этот JS-контекст его
        // не инициализировал (после перезагрузки JS нужно заново подписаться
        // на запросы токена) или если сменился hostUrl.
        const hostUrl = optionsRef.current.hostUrl ?? DEFAULT_HOST_URL;
        if (
          !(await Jazz.isInitialized()) ||
          Jazz.currentHostUrl() !== hostUrl
        ) {
          await Jazz.initialize({getToken, hostUrl});
        }
        const userName = optionsRef.current.userName;
        if (Platform.OS === 'android') {
          // Android SDK принимает ссылку целиком и разбирает её сам.
          await Jazz.joinConference({meetingUrl: meetingUrl.trim(), userName});
        } else {
          const room = await roomFromLink(meetingUrl);
          await Jazz.joinConference({
            roomId: room.id,
            roomPassword: room.password,
            roomHost: room.host ?? undefined,
            userName,
          });
        }
      } catch (e) {
        reportError(e, 'join');
      } finally {
        busyRef.current = false;
        setBusy(false);
      }
    },
    [getToken, reportError],
  );

  return {joinMeeting, busy, inMeeting, isSupported: isJazzSupported};
}
