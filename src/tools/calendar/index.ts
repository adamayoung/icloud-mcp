import type { ToolModule } from '../types.js';

/**
 * iCloud Calendar tools (CalDAV, caldav.icloud.com). Read-only.
 *
 * Planned: list calendars, list events in a date range, get an event.
 * Keep CalDAV client code in this folder and authenticate each call with `context.credentials`.
 */
export const calendarTools: ToolModule = {
  name: 'calendar',
  register(_server, _context) {
    // Tools land here in the calendar PR.
  },
};
