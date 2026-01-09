import { Router } from "express";
import passport from "passport";
import { upsertUserFromOAuth } from "../auth/upsertUserFromOAuth";
import { issueSessionCookie, clearSessionCookie } from "../auth/session";

export const authRouter = Router();

const APP_ORIGIN = process.env.APP_ORIGIN!;

const successRedirect = () => `${APP_ORIGIN}/auth/success`;
const failureRedirect = () => `${APP_ORIGIN}/auth/failure`;

// Google
authRouter.get("/google", passport.authenticate("google", { scope: ["profile", "email"] }));
authRouter.get(
  "/google/callback",
  passport.authenticate("google", { session: false, failureRedirect: failureRedirect() }),
  async (req, res) => {
    const user = await upsertUserFromOAuth(req.user as any);
    issueSessionCookie(res, { userId: user.id });
    res.redirect(successRedirect());
  }
);

// GitHub
authRouter.get("/github", passport.authenticate("github", { scope: ["user:email"] }));
authRouter.get(
  "/github/callback",
  passport.authenticate("github", { session: false, failureRedirect: failureRedirect() }),
  async (req, res) => {
    const user = await upsertUserFromOAuth(req.user as any);
    issueSessionCookie(res, { userId: user.id });
    res.redirect(successRedirect());
  }
);

// Facebook
authRouter.get("/facebook", passport.authenticate("facebook", { scope: ["email"] }));
authRouter.get(
  "/facebook/callback",
  passport.authenticate("facebook", { session: false, failureRedirect: failureRedirect() }),
  async (req, res) => {
    const user = await upsertUserFromOAuth(req.user as any);
    issueSessionCookie(res, { userId: user.id });
    res.redirect(successRedirect());
  }
);

// Logout
authRouter.post("/logout", (_req, res) => {
  clearSessionCookie(res);
  res.json({ ok: true });
});
