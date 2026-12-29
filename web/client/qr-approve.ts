import { api, qs } from "./http";
import { freshPasskey } from "./step-up";
import { passkeyAssertion } from "./webauthn";

const card = qs<HTMLElement>("[data-qr-approve]");
const kind = card.dataset.qrApprove || "";
const id = card.dataset.qrId || "";
const code = card.dataset.qrCode || "";
const controlId = card.dataset.qrControlId || "";
const controlKey = card.dataset.qrControlKey || "";
const lifetime = card.dataset.qrLifetime || "30d";

const form = qs<HTMLFormElement>("[data-qr-approve-form]");
const submitButton = qs<HTMLButtonElement>('button[type="submit"]', form);
const denyButton = qs<HTMLButtonElement>("[data-qr-deny]", card);
const stateOut = qs<HTMLElement>("[data-qr-approve-state]", card);
const errorOut = qs<HTMLElement>("[data-qr-approve-error]", card);

function showError(error: unknown) {
  if (error instanceof DOMException && error.name === "NotAllowedError") {
    errorOut.textContent = "Passkey verification cancelled.";
    return;
  }
  errorOut.textContent = error instanceof Error ? error.message : String(error);
}

function showDone(html: string) {
  form.hidden = true;
  stateOut.innerHTML = html;
}

form.addEventListener("submit", async event => {
  event.preventDefault();
  errorOut.textContent = "";
  submitButton.disabled = true;
  denyButton.disabled = true;
  const data = new FormData(form);
  try {
    if (kind === "login") {
      const wantsControl = Boolean(data.get("authorizeControl")) && controlId !== "" && controlKey !== "";
      if (wantsControl) {
        stateOut.textContent = "Verify your passkey to authorize terminal access…";
        const authStart = await api<{ authorizationId: string; options: any }>("/api/v1/control/authorize/options", {
          method: "POST",
          body: JSON.stringify({ clientId: controlId, signingPublicKey: controlKey, lifetime }),
        });
        const response = await passkeyAssertion(authStart.options);
        await api("/api/v1/control/authorize/verify", {
          method: "POST",
          body: JSON.stringify({ authorizationId: authStart.authorizationId, response }),
        });
      }
      stateOut.textContent = "Verify your passkey to approve sign-in…";
      await freshPasskey();
      const result = await api<{ ok: boolean; controlAuthorized: boolean }>(`/api/v1/auth/qr/login/${encodeURIComponent(id)}/approve`, {
        method: "POST",
        body: JSON.stringify({ code, authorizeControl: wantsControl }),
      });
      const note = result.controlAuthorized
        ? "Sign-in and browser terminal access approved. You can close this tab."
        : "Sign-in approved. You can close this tab.";
      showDone(note);
      return;
    }

    if (kind === "enroll") {
      stateOut.textContent = "Verify your passkey to enroll this device…";
      await freshPasskey();
      const result = await api<{ deviceId: string; name: string }>(`/api/v1/node/enroll/qr/${encodeURIComponent(id)}/approve`, {
        method: "POST",
        body: JSON.stringify({
          code,
          workspaceId: String(data.get("workspaceId") || ""),
          name: String(data.get("name") || ""),
        }),
      });
      const link = document.createElement("a");
      link.className = "or-button";
      link.href = `/devices/${encodeURIComponent(result.deviceId)}`;
      link.textContent = "Open device";
      form.hidden = true;
      stateOut.textContent = `Enrolled ${result.name}. No admin session was stored on it. `;
      card.appendChild(link);
    }
  } catch (error) {
    stateOut.textContent = "";
    showError(error);
    submitButton.disabled = false;
    denyButton.disabled = false;
  }
});

denyButton.addEventListener("click", async () => {
  errorOut.textContent = "";
  submitButton.disabled = true;
  denyButton.disabled = true;
  try {
    const endpoint = kind === "enroll"
      ? `/api/v1/node/enroll/qr/${encodeURIComponent(id)}/deny`
      : `/api/v1/auth/qr/login/${encodeURIComponent(id)}/deny`;
    await api(endpoint, { method: "POST", body: JSON.stringify({ code }) });
    showDone("Request denied. You can close this tab.");
  } catch (error) {
    showError(error);
    submitButton.disabled = false;
    denyButton.disabled = false;
  }
});
