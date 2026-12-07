import { useSyncExternalStore } from 'react'

import { t } from '@/lib/i18n'

// The inventory's optional columns. Reference, Stock and the row actions are
// always shown; the others can be hidden from the "Columns" menu, per browser
// (localStorage), so a tablet in portrait keeps what matters on screen.
export const OPTIONAL_COLUMNS = [
  { id: 'ipn', get label() { return t('IPN') } },
  { id: 'category', get label() { return t('Category') } },
  { id: 'value', get label() { return t('Value') } },
  { id: 'package', get label() { return t('Package') } },
  { id: 'location', get label() { return t('Location') } },
  { id: 'supplier', get label() { return t('Supplier') } },
  { id: 'status', get label() { return t('Status') } },
  { id: 'stock_value', get label() { return t('Stock Value') } },
] as const

export type OptionalColumn = (typeof OPTIONAL_COLUMNS)[number]['id']

const STORAGE_KEY = 'makerstorage.parts.hidden-columns'
const listeners = new Set<() => void>()
let cached: string | null | undefined

function read(): string {
  if (cached === undefined) {
    try {
      cached = window.localStorage.getItem(STORAGE_KEY)
    } catch {
      cached = null
    }
  }
  return cached ?? '[]'
}

function subscribe(listener: () => void) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

export function hiddenColumnsFrom(raw: string): OptionalColumn[] {
  try {
    const parsed: unknown = JSON.parse(raw)
    const known = new Set<string>(OPTIONAL_COLUMNS.map((column) => column.id))
    return Array.isArray(parsed) ? parsed.filter((id): id is OptionalColumn => typeof id === 'string' && known.has(id)) : []
  } catch {
    return []
  }
}

export function setColumnVisible(id: OptionalColumn, visible: boolean) {
  const hidden = new Set(hiddenColumnsFrom(read()))
  if (visible) hidden.delete(id)
  else hidden.add(id)
  cached = JSON.stringify([ ...hidden ])
  try {
    window.localStorage.setItem(STORAGE_KEY, cached)
  } catch {
    // Private mode: the choice lasts until the page is reloaded.
  }
  listeners.forEach((listener) => listener())
}

// The hidden columns, shared by the menu and the table.
export function useHiddenColumns(): Set<OptionalColumn> {
  const raw = useSyncExternalStore(subscribe, read, () => '[]')
  return new Set(hiddenColumnsFrom(raw))
}
