import "./styles/app.css";
import { createRoot } from "react-dom/client";
import { createWebApp } from "./base/app";
import { userApp } from "./base/user_app";

userApp.features = { realtime: false, notifications: false };
const { App, authStore } = createWebApp("acceptance");
authStore.setTokens(Reflect.get(window, "fixtureTokens")).then(() => {
  const root = document.getElementById("root");
  if (!root) throw new Error("Missing SPA root");
  createRoot(root).render(<App />);
});
