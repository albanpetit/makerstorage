import { useMemo, useState, type Dispatch, type SetStateAction } from 'react'
import { ArrowRightLeft, ShoppingBag } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Field, FieldContent, FieldLabel } from '@/components/ui/field'
import { StorageLocationSelect, type StorageLocationOption } from '@/components/storage-location-select'
import {
  Dialog,
  DialogContent,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'

import type { MoveDialogState, StorageLocationRecord } from './types'
import { t, tn } from '@/lib/i18n'
import { formatQuantity, isDecimalUnit, quantityStep } from '@/lib/quantity'

// A typed move quantity kept between the smallest step and what the zone
// holds: whole pieces, a measure to the thousandth.
function clampMove(value: number, max: number, unit: string) {
  if (!isDecimalUnit(unit)) return Math.max(1, Math.min(max, Math.floor(value)))
  return Math.max(0.001, Math.min(max, Math.round(value * 1000) / 1000))
}

// How many free bags the dialog offers as one-tap shortcuts.
const SUGGESTED_BAGS = 4
const MAX_HINT = 28

const shorten = (text: string) => (text.length > MAX_HINT ? `${text.slice(0, MAX_HINT - 1)}…` : text)

// A bag a new part would take (the server's `free`): nobody holds it, or its
// part was emptied out of it.
const isFreeBag = (zone: StorageLocationRecord) =>
  zone.location_type === 'bag' && (zone.free ?? (!zone.occupant && Number(zone.units) === 0))

// Free bags worth offering first for a move out of +fromId+: those of the
// same box (the bag's own box, or the box itself), else of any box, in
// number order.
export function suggestedFreeBags(zones: StorageLocationRecord[], fromId: number, limit = SUGGESTED_BAGS) {
  const from = zones.find((z) => z.id === fromId)
  const boxId = from?.location_type === 'bag' ? from.parent_id : from?.id
  const byNumber = (a: StorageLocationRecord, b: StorageLocationRecord) => (a.position ?? 0) - (b.position ?? 0)
  const free = zones.filter((z) => z.id !== fromId && isFreeBag(z))
  const sameBox = free.filter((z) => z.parent_id === boxId).sort(byNumber)
  return (sameBox.length > 0 ? sameBox : free).slice(0, limit)
}

interface MoveStockDialogProps {
  moveDialog: MoveDialogState | null
  setMoveDialog: Dispatch<SetStateAction<MoveDialogState | null>>
  zones: StorageLocationRecord[]
  zoneName: (id: number) => string | undefined
  valid: boolean
  onSubmit: () => void
}

// Quantities to move per component, and the destination (fixed after a drop,
// picked from a list for the bulk "Move to…" button).
export function MoveStockDialog({ moveDialog, setMoveDialog, zones, zoneName, valid, onSubmit }: MoveStockDialogProps) {
  // Bags added from the picker ("New bag"), until the page reloads.
  const [createdZones, setCreatedZones] = useState<StorageLocationOption[]>([])

  // The picker tells what each bag holds ("free", or its part, also
  // searchable) and how many units other zones hold.
  const options: StorageLocationOption[] = useMemo(() => [
    ...zones.map((zone) => {
      if (zone.location_type === 'bag') {
        const free = isFreeBag(zone)
        return {
          ...zone,
          hint: free ? t('free') : zone.occupant ? shorten(zone.occupant) : zone.code ?? undefined,
          keywords: [...(free ? [t('free')] : []), ...(zone.occupant ? [zone.occupant] : [])],
        }
      }
      return zone
    }),
    ...createdZones.filter((c) => !zones.some((z) => z.id === c.id)),
  ], [zones, createdZones])

  const pickFromId = moveDialog?.mode === 'select' ? moveDialog.fromId : null
  const suggestions = useMemo(
    () => (pickFromId != null ? suggestedFreeBags(zones, pickFromId) : []),
    [zones, pickFromId]
  )

  const setDestination = (id: number) => setMoveDialog((prev) => prev && { ...prev, toId: id })

  function setMoveRowQuantity(partId: number, quantity: number) {
    setMoveDialog((prev) => (prev
      ? { ...prev, rows: prev.rows.map((r) => (r.partId === partId ? { ...r, quantity } : r)) }
      : prev))
  }

  return (
    <Dialog open={moveDialog !== null} onOpenChange={(open) => !open && setMoveDialog(null)}>
      {/* Grid children default to min-width: auto, so the picker or a long
          part name used to stretch the content past the dialog's edge: let
          them shrink (truncate) instead. */}
      <DialogContent className="sm:max-w-xl [&>*]:min-w-0">
        <DialogHeader>
          <DialogTitle>
            {tn('Move component', 'Move {count} components', moveDialog?.rows.length ?? 0)}
          </DialogTitle>
        </DialogHeader>
        {moveDialog && (
          <div className="flex min-w-0 flex-col gap-4">
            <Field>
              <FieldLabel>
                <Label>{t('Destination zone')}</Label>
              </FieldLabel>
              <FieldContent>
                {moveDialog.mode === 'select' ? (
                  <div className="flex min-w-0 flex-col gap-2">
                    <StorageLocationSelect
                      locations={options}
                      value={moveDialog.toId != null ? String(moveDialog.toId) : ''}
                      onValueChange={(value) => value && setDestination(Number(value))}
                      placeholder={t('Choose a zone…')}
                      className="min-w-0"
                      exclude={[moveDialog.fromId]}
                      allowCreate
                      allowNewBag
                      onCreated={(zone) => setCreatedZones((list) => [...list, zone])}
                    />
                    {suggestions.length > 0 && (
                      <div className="flex flex-wrap items-center gap-1.5">
                        <span className="text-xs text-muted-foreground">{t('Free bags:')}</span>
                        {suggestions.map((bag) => (
                          <Button
                            key={bag.id}
                            type="button"
                            size="sm"
                            variant={moveDialog.toId === bag.id ? 'default' : 'outline'}
                            className="h-7 px-2 font-mono text-xs"
                            onClick={() => setDestination(bag.id)}
                          >
                            <ShoppingBag className="size-3.5" />
                            {bag.code ?? bag.name}
                          </Button>
                        ))}
                      </div>
                    )}
                  </div>
                ) : (
                  <div className="truncate rounded-md border bg-muted px-3 py-2 text-sm font-medium">
                    {moveDialog.toId != null ? zoneName(moveDialog.toId) : ''}
                  </div>
                )}
              </FieldContent>
            </Field>

            <div className="overflow-hidden rounded-lg border divide-y">
              {moveDialog.rows.map((r) => (
                <div key={r.partId} className="flex items-center gap-3 px-3 py-2">
                  <div className="min-w-0 flex-1">
                    <div className="truncate font-mono text-sm font-semibold">{r.reference}</div>
                    <div className="truncate text-xs text-muted-foreground">{r.name}</div>
                  </div>
                  <div className="flex shrink-0 items-center gap-1.5">
                    <Input
                      type="number"
                      min={isDecimalUnit(r.unit) ? 0 : 1}
                      max={r.max}
                      step={quantityStep(r.unit)}
                      value={r.quantity}
                      onChange={(e) => setMoveRowQuantity(r.partId, clampMove(Number(e.target.value) || 0, r.max, r.unit))}
                      className="h-8 w-20 text-right font-mono"
                      aria-label={t('Quantity to move for {reference}', { reference: r.reference })}
                    />
                    <span className="min-w-10 text-xs whitespace-nowrap text-muted-foreground">/ {formatQuantity(r.max, r.unit)}</span>
                  </div>
                </div>
              ))}
            </div>

            <DialogFooter className="sm:flex-wrap">
              <Button type="button" variant="outline" onClick={() => setMoveDialog(null)}>{t('Cancel')}</Button>
              <Button type="button" onClick={onSubmit} disabled={!valid}>
                <ArrowRightLeft className="size-4" />
                {t('Move')}
              </Button>
            </DialogFooter>
          </div>
        )}
      </DialogContent>
    </Dialog>
  )
}
