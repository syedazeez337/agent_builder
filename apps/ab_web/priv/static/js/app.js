import { Hooks } from "./hooks.js";

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  ?.getAttribute("content");

if (window.LiveView && window.LiveView.LiveSocket) {
  const liveSocket = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, {
    params: { _csrf_token: csrfToken },
    hooks: Hooks,
  });
  liveSocket.connect();
  window.abLiveSocket = liveSocket;
}
