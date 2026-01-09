import { prisma } from "../services/db";

type UpsertInput = {
  provider: "google" | "github" | "facebook";
  providerUserId: string;
  email?: string | null;
  displayName?: string | null;
  avatarUrl?: string | null;
};

export async function upsertUserFromOAuth(i: UpsertInput) {
  const existing = await prisma.userIdentity.findUnique({
    where: {
      provider_providerUserId: {
        provider: i.provider,
        providerUserId: i.providerUserId,
      },
    },
    include: { user: true },
  });

  if (existing) return existing.user;

  const email = (i.email || "").trim().toLowerCase();
  let user = email
    ? await prisma.user.findUnique({ where: { email } })
    : null;

  if (!user) {
    user = await prisma.user.create({
      data: {
        email: email || null,
        displayName: i.displayName || "User",
        avatarUrl: i.avatarUrl || null,
      },
    });
  }

  await prisma.userIdentity.create({
    data: {
      userId: user.id,
      provider: i.provider,
      providerUserId: i.providerUserId,
      email: email || null,
      displayName: i.displayName || null,
      avatarUrl: i.avatarUrl || null,
    },
  });

  return user;
}
