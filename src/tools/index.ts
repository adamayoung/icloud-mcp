import { accountTools } from './account/index.js';
import { calendarTools } from './calendar/index.js';
import { contactsTools } from './contacts/index.js';
import { mailTools } from './mail/index.js';
import type { ToolModule } from './types.js';

export type { ToolModule } from './types.js';

/** Every tool module the server exposes. Add new modules here. */
export const defaultToolModules: readonly ToolModule[] = [
  mailTools,
  calendarTools,
  contactsTools,
  accountTools,
];
