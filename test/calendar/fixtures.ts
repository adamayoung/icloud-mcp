import { fixture } from '../fixtures.js';

/** A one-off meeting in New York time with a VTIMEZONE, attendees and an alarm. */
export const singleEvent = fixture('ical/single-event.ics');

/** An all-day event spanning two days (DTEND exclusive). */
export const allDayEvent = fixture('ical/all-day-event.ics');

/**
 * Weekly standup on Mondays 09:30 London time from 2 Nov 2026, with 16 Nov cancelled (EXDATE)
 * and 23 Nov moved to 11:00 with a new title. The TZID has no VTIMEZONE in the file.
 */
export const weeklyEvent = fixture('ical/weekly-event.ics');

/** A daily all-day series that started long ago, to exercise the recurrence walk. */
export const oldDailyEvent = fixture('ical/old-daily-event.ics');

/** A floating time (no zone) and a UTC event. */
export const floatingEvent = fixture('ical/floating-event.ics');

export const utcEvent = fixture('ical/utc-event.ics');

/** An invitation to one occurrence of someone else's series: an override with no master. */
export const orphanOccurrence = fixture('ical/orphan-occurrence.ics');

/** A cancelled meeting: never busy. */
export const cancelledEvent = fixture('ical/cancelled-event.ics');

/** An all-day event left as busy (no TRANSP), e.g. a day off. */
export const busyAllDayEvent = fixture('ical/busy-all-day-event.ics');

/**
 * A Google-style subscription feed: one VCALENDAR holding a weekly stand-up (with one moved
 * occurrence) and a one-off meeting.
 */
export const googleFeed = fixture('ical/google-feed.ics');
