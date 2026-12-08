import type { SupabaseClient, User } from '@supabase/supabase-js';

const PAGE_SIZE = 1000;
const MAX_PAGES = 50;

/**
 * Find an auth user by email (case-insensitive) using the Admin API.
 * listUsers is paginated, so walk every page rather than only the first.
 */
export async function findAuthUserByEmail(
  adminClient: SupabaseClient,
  email: string,
): Promise<User | null> {
  const target = email.trim().toLowerCase();
  if (!target) return null;

  for (let page = 1; page <= MAX_PAGES; page++) {
    const { data, error } = await adminClient.auth.admin.listUsers({ page, perPage: PAGE_SIZE });
    if (error) {
      throw new Error(error.message);
    }
    const users = data?.users ?? [];
    const match = users.find((u) => u.email?.toLowerCase() === target);
    if (match) return match;
    if (users.length < PAGE_SIZE) break;
  }
  return null;
}
