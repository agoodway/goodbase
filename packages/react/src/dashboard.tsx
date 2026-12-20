import type { SocketStatus } from "@agoodway/goodbase-api-client";
import {
  type ComponentType,
  type ReactNode,
  createContext,
  useContext,
  useEffect,
  useRef,
  useState,
} from "react";

export interface DashboardItem {
  key: string;
  label: string;
  href: string;
  active: boolean;
  exact: boolean;
  icon?: ComponentType<{ className?: string }>;
  badge?: ReactNode;
}

export interface DashboardContextValue {
  accountSlug: string;
  accountName: string;
  userEmail: string;
  permissions: string[];
  pathname: string;
  accounts: { id: string; name: string; slug: string }[];
  onSwitchAccount: (slug: string) => void;
  onLogout: () => void;
  userMenu: { label: string; onClick: () => void }[];
  socketStatus: SocketStatus;
  unreadCount: number | string;
  navigation: {
    sections: { label: string; items: DashboardItem[] }[];
    activeNav?: string;
    sectionLabel: string;
  };
}

const DashboardContext = createContext<DashboardContextValue | null>(null);
export const DashboardProvider = DashboardContext.Provider;

export function useDashboard() {
  const value = useContext(DashboardContext);
  if (!value)
    throw new Error("useDashboard must be used inside DashboardProvider");
  return value;
}

export function useDashboardNavigation() {
  return useDashboard().navigation;
}

export function useDashboardActions() {
  const { onLogout, onSwitchAccount, userMenu } = useDashboard();
  return { onLogout, onSwitchAccount, userMenu };
}

export function useDashboardNotifications() {
  const { unreadCount, socketStatus } = useDashboard();
  return { unreadCount, socketStatus };
}

export function useDashboardDrawer(id = "app-sidebar") {
  const [drawerOpen, setDrawerOpen] = useState(false);
  const menuButtonRef = useRef<HTMLButtonElement | null>(null);
  const closeButtonRef = useRef<HTMLButtonElement | null>(null);
  const wasDrawerOpenRef = useRef(false);
  useEffect(() => {
    if (drawerOpen) {
      wasDrawerOpenRef.current = true;
      closeButtonRef.current?.focus();

      const handleKeyDown = (event: KeyboardEvent) => {
        if (event.key === "Escape") {
          setDrawerOpen(false);
        }
      };
      window.addEventListener("keydown", handleKeyDown);
      return () => {
        window.removeEventListener("keydown", handleKeyDown);
      };
    }

    if (wasDrawerOpenRef.current) {
      wasDrawerOpenRef.current = false;
      menuButtonRef.current?.focus();
    }
    return undefined;
  }, [drawerOpen]);

  return { id, drawerOpen, setDrawerOpen, menuButtonRef, closeButtonRef };
}
