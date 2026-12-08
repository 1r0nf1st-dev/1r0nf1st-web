/**
 * Validate a `returnTo` query value so it can only send the user to a path on this site.
 * Rejects absolute URLs, protocol-relative URLs (`//host`) and backslash variants (`/\host`).
 */
export function safeReturnTo(value: string | null | undefined, fallback: string): string {
  if (!value || !value.startsWith('/')) return fallback;
  if (value.startsWith('//') || value.includes('\\')) return fallback;
  if (value === '/login' || value.startsWith('/login?')) return fallback;
  return value;
}
