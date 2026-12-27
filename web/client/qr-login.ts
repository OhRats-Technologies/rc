import { api } from "./http";
import { bytesToB64url } from "./control-client";

type PendingControlIdentity = { id: string; publicKey: string; privateKey: CryptoKey };
type QRStartResponse = {
  id: string;
  code: string;
  approveUrl: string;
  qrSvg: string;
  expiresAt: number;
  pollSecret: string;
};
type QRPollResponse = {
  status: "pending" | "approved" | "denied" | "expired" | "not_found";
  userId?: string;
  controlAuthorized?: boolean;
  error?: string;
};

const CONTROL_DB = "rc-security", CONTROL_STORE = "keys";

async function createPendingControlIdentity(): Promise<PendingControlIdentity | null> {
  if (!crypto?.subtle) return null;
  try {
    const pair = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
    const publicKey = bytesToB64url(await crypto.subtle.exportKey("raw", pair.publicKey));
    const pkcs8 = await crypto.subtle.exportKey("pkcs8", pair.privateKey);
    const privateKey = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "Ed25519" }, false, ["sign"]);
    return { id: crypto.randomUUID(), publicKey, privateKey };
  } catch {
    return null;
  }
}

async function saveControlIdentity(userId: string, identity: PendingControlIdentity) {
  await new Promise<void>((resolve, reject) => {
    const open = indexedDB.open(CONTROL_DB, 1);
    open.onupgradeneeded = () => open.result.createObjectStore(CONTROL_STORE);
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const tx = open.result.transaction(CONTROL_STORE, "readwrite");
      tx.objectStore(CONTROL_STORE).put(identity, `control-identity:${userId}`);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    };
  });
}

export function initQRLogin(destination: () => string, onError: (error: unknown) => void) {
  const panel = document.querySelector<HTMLElement>("[data-qr-login]");
  if (!panel) return;
  const startButton = panel.querySelector<HTMLButtonElement>("[data-qr-start]");
  const box = panel.querySelector<HTMLElement>("[data-qr-box]");
  const svgSlot = panel.querySelector<HTMLElement>("[data-qr-svg]");
  const codeSlot = panel.querySelector<HTMLElement>("[data-qr-code]");
  const statusSlot = panel.querySelector<HTMLElement>("[data-qr-status]");
  const cancelButton = panel.querySelector<HTMLButtonElement>("[data-qr-cancel]");
  const lifetimeSelect = document.querySelector<HTMLSelectElement>('#login-form select[name="lifetime"]');
  if (!startButton || !box || !svgSlot || !codeSlot || !statusSlot || !cancelButton) return;

  let pollTimer: number | undefined;
  let active = false;

  const stop = (resetText?: string) => {
    active = false;
    if (pollTimer !== undefined) {
      window.clearTimeout(pollTimer);
      pollTimer = undefined;
    }
    box.hidden = true;
    startButton.hidden = false;
    startButton.disabled = false;
    if (resetText) statusSlot.textContent = resetText;
  };

  cancelButton.addEventListener("click", () => stop("Scan with a signed-in phone and confirm the code matches."));

  startButton.addEventListener("click", async () => {
    onError("");
    startButton.disabled = true;
    try {
      const lifetime = lifetimeSelect?.value || "1d";
      const control = await createPendingControlIdentity();
      const body: Record<string, string> = { lifetime };
      if (control) {
        body.controlClientId = control.id;
        body.controlSigningPublicKey = control.publicKey;
      }
      const started = await api<QRStartResponse>("/api/v1/auth/qr/start", {
        method: "POST",
        body: JSON.stringify(body),
      });
      // Render server-generated monochrome SVG from our pure Go encoder.
      svgSlot.innerHTML = started.qrSvg;
      codeSlot.textContent = started.code;
      statusSlot.textContent = "Scan with a signed-in phone and confirm the code matches.";
      startButton.hidden = true;
      box.hidden = false;
      active = true;

      const poll = async () => {
        if (!active) return;
        try {
          const result = await api<QRPollResponse>("/api/v1/auth/qr/poll", {
            method: "POST",
            body: JSON.stringify({ id: started.id, pollSecret: started.pollSecret }),
          });
          if (!active) return;
          if (result.status === "pending") {
            pollTimer = window.setTimeout(poll, 1500);
            return;
          }
          if (result.status === "approved") {
            if (control && result.controlAuthorized && result.userId) {
              try { await saveControlIdentity(result.userId, control); } catch { /* non-fatal */ }
            }
            statusSlot.textContent = "Approved. Signing you in…";
            location.href = destination();
            return;
          }
          stop();
          onError(result.status === "denied" ? "QR sign-in was denied on your phone." : "QR code expired. Try again.");
        } catch (error) {
          if (!active) return;
          stop();
          onError(error);
        }
      };
      pollTimer = window.setTimeout(poll, 1500);
    } catch (error) {
      startButton.disabled = false;
      onError(error);
    }
  });
}
