"use client";

import { createContext, useContext, useState } from "react";

type AppContextType = {
  currentTimestamp: number;
  setCurrentTimestamp: (value: number) => void;
};
/// For localhost testing
const AppContext = createContext<AppContextType | undefined>(undefined);

export function AppProvider({
  children,
}: {
  children: React.ReactNode;
}) {
  const [currentTimestamp, setCurrentTimestamp] = useState(0);

  return (
    <AppContext.Provider
      value={{
        currentTimestamp,
        setCurrentTimestamp,
      }}
    >
      {children}
    </AppContext.Provider>
  );
}

export function useApp() {
  const context = useContext(AppContext);

  if (!context) {
    throw new Error("useApp must be used inside AppProvider");
  }

  return context;
}