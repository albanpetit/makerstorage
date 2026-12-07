import { useMemo, useState } from 'react'
import { router } from '@inertiajs/react'
import { Plus, X } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { StorageLocationSelect, type StorageLocationOption } from '@/components/storage-location-select'

import type { Order, OrderLine } from './types'
import { t, tn } from '@/lib/i18n'
import { formatQuantity, parseQuantity, quantityStep, sumQuantities } from '@/lib/quantity'

interface AllocationDialogProps {
  order: Order
  allocLine: OrderLine | null
  onClose: () => void
  storageLocations: StorageLocationOption[]
}

function initialRows(line: OrderLine | null) {
  if (!line) return []
  return line.allocations.length > 0
    ? line.allocations.map((a) => ({ storage_location_id: a.storage_location_id as number | null, quantity: String(a.quantity) }))
    : [{ storage_location_id: null, quantity: String(line.quantity) }]
}

// Split one line's received quantity across storage zones. Remount (via
// `key`) when opening it for a line so the rows start from its saved split.
export function AllocationDialog({ order, allocLine, onClose, storageLocations }: AllocationDialogProps) {
  const [allocRows, setAllocRows] = useState<{ storage_location_id: number | null; quantity: string }[]>(() => initialRows(allocLine))
  // Zones and bags created from one row's picker, offered in every row.
  const [createdZones, setCreatedZones] = useState<StorageLocationOption[]>([])
  const zones = useMemo(() => [...storageLocations, ...createdZones], [storageLocations, createdZones])

  const patchAllocations = (line: OrderLine, allocations: { storage_location_id: number; quantity: number }[]) => {
    router.patch(
      `/orders/${order.id}/order_lines/${line.id}`,
      { order_line: { allocations } },
      { preserveScroll: true, onSuccess: onClose }
    )
  }

  return (
    <Dialog open={allocLine !== null} onOpenChange={(o) => !o && onClose()}>
      {/* Grid children default to min-width: auto, so one row wider than the
          dialog (long French buttons on a tablet) used to stretch every row
          past its right edge: let them shrink and wrap instead. */}
      <DialogContent className="sm:max-w-2xl [&>*]:min-w-0">
        {allocLine && (() => {
          const total = sumQuantities(allocRows.map((r) => parseQuantity(r.quantity) ?? 0))
          const remaining = sumQuantities([ allocLine.quantity, -total ])
          const complete = allocRows.length > 0 &&
            allocRows.every((r) => r.storage_location_id != null && (parseQuantity(r.quantity) ?? 0) > 0) &&
            remaining === 0
          return (
            <>
              <DialogHeader>
                <DialogTitle>{t('Storage for {reference}', { reference: allocLine.part.reference })}</DialogTitle>
                <DialogDescription>
                  {tn(
                    'Split the {count} received unit across one or more zones. They must add up to {count}.',
                    'Split the {count} received units across one or more zones. They must add up to {count}.',
                    allocLine.quantity,
                  )}
                </DialogDescription>
              </DialogHeader>

              <div className="space-y-2 py-4">
                {allocRows.map((row, i) => (
                  <div key={i} className="flex items-center gap-2">
                    <StorageLocationSelect
                      locations={zones}
                      value={row.storage_location_id != null ? String(row.storage_location_id) : ''}
                      onValueChange={(value) => setAllocRows((rows) => rows.map((r, idx) => (idx === i ? { ...r, storage_location_id: value ? Number(value) : null } : r)))}
                      placeholder={t('Select a zone')}
                      className="min-w-0 flex-1"
                      allowCreate
                      allowNewBag
                      onCreated={(zone) => setCreatedZones((list) => [...list, zone])}
                    />
                    <Input
                      type="number"
                      min={0}
                      step={quantityStep(allocLine.part.unit)}
                      value={row.quantity}
                      onChange={(e) => setAllocRows((rows) => rows.map((r, idx) => (idx === i ? { ...r, quantity: e.target.value } : r)))}
                      className="h-9 w-20 shrink-0 text-right font-mono"
                    />
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t('Remove zone')}
                      className="shrink-0"
                      disabled={allocRows.length === 1}
                      onClick={() => setAllocRows((rows) => rows.filter((_, idx) => idx !== i))}
                    >
                      <X className="size-4 text-muted-foreground" />
                    </Button>
                  </div>
                ))}

                <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 pt-1">
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    onClick={() => setAllocRows((rows) => [...rows, { storage_location_id: null, quantity: '' }])}
                  >
                    <Plus className="size-4" />
                    {t('Add zone')}
                  </Button>
                  <span className={`text-xs ${remaining === 0 ? 'text-muted-foreground' : 'text-amber-600 dark:text-amber-400'}`}>
                    {remaining === 0 ? t('All units allocated') : remaining > 0 ? t('{count} left to allocate', { count: formatQuantity(remaining, allocLine.part.unit) }) : t('{count} over', { count: formatQuantity(-remaining, allocLine.part.unit) })}
                  </span>
                </div>
              </div>

              <DialogFooter className="sm:flex-wrap sm:justify-between">
                <Button
                  type="button"
                  variant="ghost"
                  onClick={() => patchAllocations(allocLine, [])}
                >
                  {t('Clear (use default location)')}
                </Button>
                <div className="flex flex-col-reverse gap-2 sm:ml-auto sm:flex-row">
                  <Button type="button" variant="outline" onClick={onClose}>
                    {t('Cancel')}
                  </Button>
                  <Button
                    type="button"
                    disabled={!complete}
                    onClick={() =>
                      patchAllocations(
                        allocLine,
                        allocRows.map((r) => ({ storage_location_id: r.storage_location_id as number, quantity: parseQuantity(r.quantity) ?? 0 }))
                      )
                    }
                  >
                    {t('Save split')}
                  </Button>
                </div>
              </DialogFooter>
            </>
          )
        })()}
      </DialogContent>
    </Dialog>
  )
}
