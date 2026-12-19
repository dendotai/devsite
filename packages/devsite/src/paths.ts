// The paths outside the home (/Applications); DEVSITE_SYSTEM_ROOT points them at a scratch directory in tests.
import { join } from "node:path";

export const systemPath = (env: { DEVSITE_SYSTEM_ROOT?: string }, ...parts: string[]) =>
  join(env.DEVSITE_SYSTEM_ROOT || "/", ...parts);
