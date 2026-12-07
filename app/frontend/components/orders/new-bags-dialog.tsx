import { useMemo, useState } from 'react'
import { router } from '@inertiajs/react'

import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Label } from '@/components/ui/label'
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select'
import type { StorageLocationOption } from '@/components/storage-location-select'

import type { BagPlan, Order } from './types'
import { t, tn } from '@/lib/i18n'

interface NewBagsDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  order: Order
  plan: BagPlan
  storageLocations: StorageLocationOption[]
}

// Remembered per browser so the box is chosen once, not on every order.
const BOX_KEY = 'makerstorage:new-bags-box'

// "A-4" + 3 → "A-7".
const bagCodeAfter = (code: string, steps: number) =>
  code.replace(/(\d+)$/, (n) => String(Number(n) + steps))

// One click for a whole order (box & bag numbering): lines whose component
// already has a bag go to it, the others get a new bag each in the chosen box
// (OrdersController#assign_new_bags). Lines split by hand are kept.
export function NewBagsDialog({ open, onOpenChange, order, plan, storageLocations }: NewBagsDialogProps) {
  const boxes = useMemo(
    () => storageLocations.filter((l) => l.location_type === 'box' && l.next_bag_code),
    [storageLocations]
  )
  const [boxId, setBoxId] = useState(() => {
    const saved = typeof window !== 'undefined' ? window.localStorage.getItem(BOX_KEY) : null
    return boxes.some((b) => String(b.id) === saved) ? (saved as string) : boxes[0] ? String(boxes[0].id) : ''
  })
  const [processing, setProcessing] = useState(false)
  const box = boxes.find((b) => String(b.id) === boxId)

  const submit = () => {
    if (!box) return
    window.localStorage.setItem(BOX_KEY, boxId)
    router.post(
      `/orders/${order.id}/assign_new_bags`,
      { box_id: box.id },
      {
        preserveScroll: true,
        onStart: () => setProcessing(true),
        onFinish: () => setProcessing(false),
        onSuccess: () => onOpenChange(false),
      }
    )
  }

  const first = box?.next_bag_code ?? ''
  const last = first && plan.new > 1 ? bagCodeAfter(first, plan.new - 1) : first

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{t('A bag for every line')}</DialogTitle>
          <DialogDescription>
            {t('Each component without a bag gets a new one in this box, and its code becomes the component’s IPN. Components that already have a bag keep it.')}
          </DialogDescription>
        </DialogHeader>

        <div className="space-y-4 py-2">
          <div className="space-y-2">
            <Label htmlFor="new-bags-box">{t('Box for the new bags')}</Label>
            <Select value={boxId} onValueChange={setBoxId}>
              <SelectTrigger id="new-bags-box" className="w-full">
                <SelectValue placeholder={t('Choose a box')} />
              </SelectTrigger>
              <SelectContent>
                {boxes.map((b) => (
                  <SelectItem key={b.id} value={String(b.id)}>
                    {b.short_name ?? b.name} <span className="text-muted-foreground">{t('next bag {code}', { code: b.next_bag_code as string })}</span>
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
          </div>

          <ul className="space-y-1 text-sm">
            <li>
              {plan.new === 0
                ? t('No new bag needed.')
                : plan.new === 1
                  ? t('1 new bag: {first}', { first })
                  : t('{count} new bags: {first} to {last}', { count: plan.new, first, last })}
            </li>
            {plan.existing > 0 && (
              <li className="text-muted-foreground">
                {tn('{count} line goes to its component’s bag.', '{count} lines go to their component’s bag.', plan.existing)}
              </li>
            )}
            {plan.kept > 0 && (
              <li className="text-muted-foreground">
                {tn('{count} line already split is kept.', '{count} lines already split are kept.', plan.kept)}
              </li>
            )}
          </ul>
        </div>

        <DialogFooter>
          <Button type="button" variant="outline" onClick={() => onOpenChange(false)}>
            {t('Cancel')}
          </Button>
          <Button type="button" disabled={!box || processing || plan.new + plan.existing === 0} onClick={submit}>
            {plan.new > 0 ? tn('Add {count} bag', 'Add {count} bags', plan.new) : t('Store in bags')}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
