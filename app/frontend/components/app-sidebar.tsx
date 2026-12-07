import { Link, usePage, router, useForm } from '@inertiajs/react'
import { FormEvent, useState, useSyncExternalStore } from 'react'
import { useTheme } from 'next-themes'
import {
  LayoutDashboard,
  List,
  FolderTree,
  Box,
  Cpu,
  Tag,
  SlidersHorizontal,
  ScanLine,
  ArrowLeftRight,
  Truck,
  ShoppingCart,
  AlertTriangle,
  ClipboardList,
  ClipboardCheck,
  HandHelping,
  Users,
  Settings,
  History,
  ChevronUp,
  LogOut,
  User,
  ChevronsUpDown,
  Check,
  Plus,
  Sun,
  Moon,
  FlaskConical,
} from 'lucide-react'

import {
  Sidebar,
  SidebarContent,
  SidebarFooter,
  SidebarGroup,
  SidebarGroupContent,
  SidebarGroupLabel,
  SidebarHeader,
  SidebarMenu,
  SidebarMenuBadge,
  SidebarMenuButton,
  SidebarMenuItem,
  SidebarSeparator,
} from '@/components/ui/sidebar'
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Avatar, AvatarFallback } from '@/components/ui/avatar'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Field, FieldContent, FieldError, FieldLabel } from '@/components/ui/field'
import logo from '/assets/logo.svg'
import { t, tn } from '@/lib/i18n'
import { clearOfflineData } from '@/lib/offline-scanner'

const navigationItems = [
  { get title() { return t('Dashboard') }, url: '/', icon: LayoutDashboard },
  { get title() { return t('Inventory') }, url: '/parts', icon: List },
  { get title() { return t('Categories') }, url: '/categories', icon: FolderTree },
  { get title() { return t('Footprints') }, url: '/footprints', icon: Cpu },
  { get title() { return t('Tags') }, url: '/tags', icon: Tag },
  { get title() { return t('Parameters') }, url: '/parameters', icon: SlidersHorizontal },
  { get title() { return t('Storage Zones') }, url: '/storage_locations', icon: Box },
  { get title() { return t('Scanner') }, url: '/scan', icon: ScanLine },
  { get title() { return t('Movements') }, url: '/stock_movements', icon: ArrowLeftRight },
  { get title() { return t('Stocktakes') }, url: '/stocktakes', icon: ClipboardCheck },
  { get title() { return t('Suppliers') }, url: '/suppliers', icon: Truck },
  { get title() { return t('Orders') }, url: '/orders', icon: ShoppingCart },
  { get title() { return t('Projects') }, url: '/projects', icon: ClipboardList },
  { get title() { return t('Loans') }, url: '/loans', icon: HandHelping, badgeKey: 'loans' as const },
  { get title() { return t('Alerts') }, url: '/alerts', icon: AlertTriangle, badgeKey: 'alerts' as const },
  { get title() { return t('Members & Roles') }, url: '/members', icon: Users },
  { get title() { return t('Activity') }, url: '/activity', icon: History, adminOnly: true },
  { get title() { return t('Settings') }, url: '/settings', icon: Settings, adminOnly: true },
]

const ORG_BADGE_COLORS = [
  'bg-blue-600', 'bg-purple-600', 'bg-emerald-600', 'bg-amber-600', 'bg-pink-600', 'bg-cyan-600',
]

const subscribeNothing = () => () => {}

function ThemeToggle() {
  const { resolvedTheme, setTheme } = useTheme()
  // The theme is only known in the browser: false while server-rendering.
  const mounted = useSyncExternalStore(subscribeNothing, () => true, () => false)

  return (
    <Button
      variant="ghost"
      size="icon-sm"
      aria-label={t('Toggle theme')}
      onClick={() => setTheme(resolvedTheme === 'dark' ? 'light' : 'dark')}
    >
      {mounted && resolvedTheme === 'light' ? <Moon /> : <Sun />}
    </Button>
  )
}

function initials(name: string) {
  const words = name.trim().split(/\s+/)
  return words.length === 1
    ? words[0].slice(0, 2).toUpperCase()
    : (words[0][0] + words[1][0]).toUpperCase()
}

interface Organization {
  id: number
  name: string
  demo?: boolean
  logo_url?: string | null
}

interface CurrentOrganization extends Organization {
  member_count: number
}

interface UserInfo {
  email: string
  firstname: string
  lastname: string
}

interface PageProps {
  [key: string]: unknown
  auth?: {
    user?: UserInfo
    current_organization?: CurrentOrganization
    organizations?: Organization[]
    alerts_count?: number
    overdue_loans_count?: number
    is_organization_admin?: boolean
    pending_invitations_count?: number
  }
}

export function AppSidebar() {
  const page = usePage<PageProps>()
  const { auth } = page.props
  const currentPath = page.url
  const user = auth?.user
  const currentOrganization = auth?.current_organization
  const organizations = auth?.organizations || []
  const alertsCount = auth?.alerts_count || 0
  const overdueLoansCount = auth?.overdue_loans_count || 0
  const pendingInvitationsCount = auth?.pending_invitations_count || 0
  const isOrganizationAdmin = auth?.is_organization_admin || false
  const visibleNavigationItems = navigationItems.filter((item) => !item.adminOnly || isOrganizationAdmin)

  const userDisplayName = user
    ? `${user.firstname} ${user.lastname}`.trim() || user.email.split('@')[0]
    : t('User')
  const userEmail = user?.email || ''
  const userInitials = user
    ? `${user.firstname?.[0] || ''}${user.lastname?.[0] || ''}`.toUpperCase() || user.email.slice(0, 2).toUpperCase()
    : 'U'

  const handleOrganizationSwitch = (orgId: number) => {
    router.post(`/organizations/${orgId}/switch`, {}, {
      preserveState: false,
      preserveScroll: true,
    })
  }

  const [createOpen, setCreateOpen] = useState(false)
  const createForm = useForm({ organization: { name: '' } })

  const openCreateDialog = () => {
    createForm.reset()
    createForm.clearErrors()
    setCreateOpen(true)
  }

  const submitCreate = (e: FormEvent) => {
    e.preventDefault()
    createForm.post('/organizations', {
      preserveScroll: true,
      onSuccess: () => setCreateOpen(false),
    })
  }

  return (
    <>
    <Sidebar collapsible="icon">
      <SidebarHeader>
        <Link href="/" className="flex items-center gap-2.5 px-2 pt-1 pb-2 transition-opacity hover:opacity-80 group-data-[collapsible=icon]:px-0">
          <img src={logo} alt={t('Makerstorage')} className="size-7 rounded-md" />
          <span className="text-sm font-semibold tracking-tight group-data-[collapsible=icon]:hidden">{t('Makerstorage')}</span>
        </Link>

        <SidebarMenu>
          <SidebarMenuItem>
            <DropdownMenu>
              <DropdownMenuTrigger asChild>
                <SidebarMenuButton
                  size="lg"
                  className="data-[state=open]:bg-sidebar-accent data-[state=open]:text-sidebar-accent-foreground"
                >
                  <div
                    className={`flex aspect-square size-8 shrink-0 items-center justify-center overflow-hidden rounded-md text-xs font-bold text-white ${currentOrganization?.logo_url ? 'bg-muted' : currentOrganization ? ORG_BADGE_COLORS[currentOrganization.id % ORG_BADGE_COLORS.length] : 'bg-muted-foreground'}`}
                  >
                    {currentOrganization?.logo_url ? (
                      <img src={currentOrganization.logo_url} alt="" className="size-full object-cover" />
                    ) : currentOrganization ? (
                      initials(currentOrganization.name)
                    ) : (
                      '–'
                    )}
                  </div>
                  <div className="grid flex-1 text-left text-sm leading-tight">
                    <span className="truncate font-semibold">
                      {currentOrganization?.name || t('Select Organization')}
                    </span>
                    <span className="truncate text-xs text-muted-foreground">
                      {currentOrganization
                        ? tn('Team · {count} member', 'Team · {count} members', currentOrganization.member_count)
                        : t('No organization')}
                    </span>
                  </div>
                  <ChevronsUpDown className="ml-auto size-4 group-data-[collapsible=icon]:hidden" />
                </SidebarMenuButton>
              </DropdownMenuTrigger>
              <DropdownMenuContent
                className="min-w-[--radix-dropdown-menu-trigger-width] max-w-80 rounded-lg"
                align="start"
                sideOffset={4}
              >
                <DropdownMenuLabel className="text-xs text-muted-foreground">
                  {t('Organizations')}
                </DropdownMenuLabel>
                {organizations.map((org) => (
                  <DropdownMenuItem
                    key={org.id}
                    onClick={() => handleOrganizationSwitch(org.id)}
                    className="cursor-pointer gap-2 p-2"
                  >
                    <div className={`flex size-6 items-center justify-center overflow-hidden rounded-sm text-[10px] font-bold text-white ${org.logo_url ? 'bg-muted' : ORG_BADGE_COLORS[org.id % ORG_BADGE_COLORS.length]}`}>
                      {org.logo_url ? (
                        <img src={org.logo_url} alt="" className="size-full object-cover" />
                      ) : (
                        initials(org.name)
                      )}
                    </div>
                    <span className="flex-1 truncate">{org.name}</span>
                    {currentOrganization?.id === org.id && (
                      <Check className="size-4 shrink-0" />
                    )}
                  </DropdownMenuItem>
                ))}
                <DropdownMenuSeparator />
                <DropdownMenuItem onClick={openCreateDialog} className="gap-2 p-2 cursor-pointer">
                  <div className="flex size-6 items-center justify-center rounded-md border bg-background">
                    <Plus className="size-4" />
                  </div>
                  <span className="text-muted-foreground">{t('Create organization')}</span>
                </DropdownMenuItem>
                {!organizations.some((org) => org.demo) && (
                  <DropdownMenuItem onClick={() => router.post('/onboarding/demo')} className="gap-2 p-2 cursor-pointer">
                    <div className="flex size-6 items-center justify-center rounded-md border bg-background">
                      <FlaskConical className="size-4" />
                    </div>
                    <span className="text-muted-foreground">{t('Explore a demo organization')}</span>
                  </DropdownMenuItem>
                )}
              </DropdownMenuContent>
            </DropdownMenu>
          </SidebarMenuItem>
        </SidebarMenu>
      </SidebarHeader>

      <SidebarSeparator className="mx-0" />

      <SidebarContent>
        <SidebarGroup>
          <SidebarGroupLabel>{t('General')}</SidebarGroupLabel>
          <SidebarGroupContent>
            <SidebarMenu>
              {visibleNavigationItems.map((item) => (
                <SidebarMenuItem key={item.title}>
                  <SidebarMenuButton asChild tooltip={item.title} isActive={currentPath === item.url}>
                    <Link href={item.url}>
                      <item.icon />
                      <span>{item.title}</span>
                    </Link>
                  </SidebarMenuButton>
                  {item.badgeKey === 'alerts' && alertsCount > 0 && (
                    <SidebarMenuBadge className="bg-destructive/15 text-destructive">
                      {alertsCount}
                    </SidebarMenuBadge>
                  )}
                  {item.badgeKey === 'loans' && overdueLoansCount > 0 && (
                    <SidebarMenuBadge className="bg-destructive/15 text-destructive" title={t('Overdue loans')}>
                      {overdueLoansCount}
                    </SidebarMenuBadge>
                  )}
                </SidebarMenuItem>
              ))}
            </SidebarMenu>
          </SidebarGroupContent>
        </SidebarGroup>
      </SidebarContent>

      <SidebarSeparator className="mx-0" />

      <SidebarFooter>
        <SidebarMenu>
          <SidebarMenuItem className="flex items-center gap-2 group-data-[collapsible=icon]:flex-col">
            <DropdownMenu>
              <DropdownMenuTrigger asChild>
                <SidebarMenuButton
                  size="lg"
                  className="flex-1 data-[state=open]:bg-sidebar-accent data-[state=open]:text-sidebar-accent-foreground"
                >
                  <Avatar className="size-8 shrink-0">
                    <AvatarFallback>{userInitials}</AvatarFallback>
                  </Avatar>
                  <div className="grid flex-1 text-left text-sm leading-tight">
                    <span className="truncate font-semibold">{userDisplayName}</span>
                    <span className="truncate text-xs text-muted-foreground">{userEmail}</span>
                  </div>
                  {pendingInvitationsCount > 0 && (
                    <Badge className="ml-auto" aria-label={tn('{count} pending invitation', '{count} pending invitations', pendingInvitationsCount)}>
                      {pendingInvitationsCount}
                    </Badge>
                  )}
                  <ChevronUp className={`${pendingInvitationsCount > 0 ? 'size-4' : 'ml-auto size-4'} group-data-[collapsible=icon]:hidden`} />
                </SidebarMenuButton>
              </DropdownMenuTrigger>
              <DropdownMenuContent
                className="w-[--radix-dropdown-menu-trigger-width] min-w-56 rounded-lg"
                side="top"
                align="end"
                sideOffset={4}
              >
                <DropdownMenuItem asChild>
                  <Link href="/profile" className="cursor-pointer">
                    <User className="mr-2 size-4" />
                    {t('Profile')}
                    {pendingInvitationsCount > 0 && (
                      <Badge variant="secondary" className="ml-auto">
                        {tn('{count} invitation', '{count} invitations', pendingInvitationsCount)}
                      </Badge>
                    )}
                  </Link>
                </DropdownMenuItem>
                <DropdownMenuSeparator />
                <DropdownMenuItem asChild>
                  <Link href="/logout" method="delete" as="button" className="w-full cursor-pointer" onClick={() => void clearOfflineData()}>
                    <LogOut className="mr-2 size-4" />
                    {t('Log out')}
                  </Link>
                </DropdownMenuItem>
              </DropdownMenuContent>
            </DropdownMenu>
            <ThemeToggle />
          </SidebarMenuItem>
        </SidebarMenu>
      </SidebarFooter>
    </Sidebar>

    <Dialog open={createOpen} onOpenChange={setCreateOpen}>
      <DialogContent>
        <form onSubmit={submitCreate}>
          <DialogHeader>
            <DialogTitle>{t('Create organization')}</DialogTitle>
            <DialogDescription>
              {t('You\'ll be added as its owner and switched to it right away.')}
            </DialogDescription>
          </DialogHeader>
          <div className="py-4">
            <Field>
              <FieldLabel>
                <Label htmlFor="new-org-name">{t('Name')}</Label>
              </FieldLabel>
              <FieldContent>
                <Input
                  id="new-org-name"
                  value={createForm.data.organization.name}
                  onChange={(e) => createForm.setData('organization', { name: e.target.value })}
                  placeholder={t('Acme Fablab')}
                  autoFocus
                  aria-invalid={!!createForm.errors['organization.name']}
                />
              </FieldContent>
              {createForm.errors['organization.name'] && (
                <FieldError>{createForm.errors['organization.name']}</FieldError>
              )}
            </Field>
          </div>
          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => setCreateOpen(false)}>
              {t('Cancel')}
            </Button>
            <Button type="submit" disabled={createForm.processing}>
              {t('Create')}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
    </>
  )
}
