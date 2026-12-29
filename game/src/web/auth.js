// Sessions: an Argon2id hash per account (game_accounts) and a signed cookie
// (HS256, secret game-session-key) that names the player.
import { hashPassword, jwt, verifyPassword } from "tagline:crypto";
import { db } from "tagline:data";
import { secrets } from "tagline:secrets";
import { playerIdOf } from "../world/players.js";
import { ACCOUNTS } from "../world/store.js";

const COOKIE = "game_session";
const SESSION_SECONDS = 7 * 24 * 3600;
const AUDIENCE = "game";
// Verified when the account does not exist, so a wrong name takes as long
// to refuse as a wrong password.
const DUMMY_HASH =
    "$argon2id$v=19$m=19456,t=2,p=1$8PiSdh59unjePgM3ECQRaA+oHCxv1n1kHVusoIr6Ah4$lqxSNZxINnHfognuiMVljYt7b51TxkY8Q1uIYTq58Gc";

const key = () => secrets.require("game-session-key");

const cookieOptions = (req) => ({
    path: req.prefix || "/",
    httpOnly: true,
    sameSite: "lax",
    secure: req.get("x-forwarded-proto") === "https",
});

export { hashPassword };

/** The id of the player with this name and password, or null. */
export async function checkPassword(name, password) {
    const id = playerIdOf(name);
    const account = id && (await db.get(ACCOUNTS, id));
    const valid = await verifyPassword(String(password ?? ""), account?.data.hash ?? DUMMY_HASH);
    return account && valid ? id : null;
}

export async function signIn(req, res, id) {
    const token = await jwt.sign({ sub: id }, await key(), {
        audience: AUDIENCE,
        expiresIn: SESSION_SECONDS,
    });
    res.cookie(COOKIE, token, { ...cookieOptions(req), maxAge: SESSION_SECONDS });
}

export const signOut = (req, res) => res.clearCookie(COOKIE, cookieOptions(req));

/** Sets req.playerId from a valid session cookie. */
export async function session(req, res, next) {
    const token = req.cookies[COOKIE];
    if (token) {
        const secret = await key();
        try {
            const claims = await jwt.verify(token, {
                secret,
                algorithms: ["HS256"],
                audience: AUDIENCE,
            });
            req.playerId = claims.sub;
        } catch {
            // Expired or tampered with: signed out.
        }
    }
    return next();
}

/** Sends visitors who are not signed in to the sign-in page. */
export function signedIn(req, res, next) {
    if (req.playerId) return next();
    const login = req.url("/login");
    if (req.htmx.request) {
        res.hx.redirect(login);
        return "";
    }
    return res.redirect(login);
}
