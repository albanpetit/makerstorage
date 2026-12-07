import { ReactNode } from 'react'
import { SidebarProvider, SidebarInset } from '@/components/ui/sidebar'
import { AppSidebar } from '@/components/app-sidebar'
import { DemoBanner } from '@/components/demo-banner'
import { UndoMovementToast } from '@/components/undo-movement-toast'

interface AppLayoutProps {
  children: ReactNode
  header?: ReactNode
}

// The sidebar's open state is kept in a cookie by SidebarProvider. Without one,
// it starts as an icon rail below 1280 px (tablets), where 16 rem of menu would
// squeeze the page, and open on wider screens.
function initialSidebarOpen() {
  if (typeof document === 'undefined') return true
  const saved = document.cookie.match(/(?:^|; )sidebar_state=(true|false)/)
  if (saved) return saved[1] === 'true'
  return window.innerWidth >= 1280
}

export function AppLayout({ children, header }: AppLayoutProps) {
  return (
    <SidebarProvider defaultOpen={initialSidebarOpen()}>
      <AppSidebar />
      <UndoMovementToast />
      <SidebarInset className="min-w-0">
        <DemoBanner />
        {header}
        <div className="min-w-0 flex-1 p-4">
          {children}
        </div>
      </SidebarInset>
    </SidebarProvider>
  )
}
