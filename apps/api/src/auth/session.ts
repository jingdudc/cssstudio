import jwt from "jsonwebtoken";
import type { Response } from "express";

const COOKIE_NAME = "cssstudio_session";

export function issueSessionCookie(res: Response, payload: { userId: string }) {
  const secret = process.env.SESSION_JWT_SECRET!;
  const token = jwt.sign({ sub: payload.userId }, secret, { expiresIn: "30d" });

  res.cookie(COOKIE_NAME, token, {
    httpOnly: true,
    secure: true,
    sameSite: "lax",
    path: "/",
    maxAge: 30 * 24 * 60 * 60 * 1000,
  });
}

export function clearSessionCookie(res: Response) {
  res.clearCookie(COOKIE_NAME, { path: "/" });
}
