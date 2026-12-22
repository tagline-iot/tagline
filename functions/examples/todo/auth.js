// The todos example's users and sessions (see ../todo.js): Argon2id hashes
// in the todo-users secret, and a signed session cookie (HS256,
// todo-session-key).
import { jwt } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import _ from "tagline:underscore";

export const COOKIE = "todo_session";
export const SESSION_SECONDS = 8 * 3600;
// Verified against when the user does not exist, so a wrong name takes as
// long as a wrong password.
export const DUMMY_HASH =
    "$argon2id$v=19$m=19456,t=2,p=1$8PiSdh59unjePgM3ECQRaA+oHCxv1n1kHVusoIr6Ah4$lqxSNZxINnHfognuiMVljYt7b51TxkY8Q1uIYTq58Gc";

export async function users() {
    const parsed = JSON.parse(await secrets.require("todo-users"));
    if (!_.isObject(parsed) || _.isArray(parsed))
        throw new Error("todo-users must be a JSON object");
    return parsed;
}

export const sessionKey = () => secrets.require("todo-session-key");
const secure = (req) => req.get("x-forwarded-proto") === "https";
export const cookieOptions = (req) => ({
    path: req.prefix || "/",
    httpOnly: true,
    sameSite: "lax",
    secure: secure(req),
});

/** Sets req.user = {name, roles} from a valid session cookie; otherwise leaves it unset. */
export async function session(req, res, next) {
    const token = req.cookies[COOKIE];
    if (token) {
        const secret = await sessionKey();
        let claims = null;
        try {
            claims = await jwt.verify(token, { secret, algorithms: ["HS256"], audience: "todo" });
        } catch {
            // Expired or tampered with: signed out.
        }
        const account = claims && (await users())[claims.sub];
        if (account) req.user = { name: claims.sub, roles: [].concat(account.roles ?? []) };
    }
    return next();
}

/** Sends signed-out visitors to the sign-in page; htmx requests load it as a whole page. */
export function signedIn(req, res, next) {
    if (req.user) return next();
    const login = req.url("/login");
    if (req.htmx.request) {
        res.hx.redirect(login);
        return "";
    }
    return res.redirect(login);
}

export const canWrite = (req) => req.user.roles.includes("write");
