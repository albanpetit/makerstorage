import { useEffect } from 'react'
import { router, usePage } from '@inertiajs/react'
import { toast } from 'sonner'

import { t } from '@/lib/i18n'
import type { Flash } from '@/types'

// The movement whose toast was already shown: the layout remounts on every
// page, and the flash can be read twice before the next request clears it.
let lastShown: number | null = null

// Right after a stock movement (part sheet, scanner, movements page), a toast
// offers to undo it: the server writes the reverse movement
// (StockMovement#undo!, the author only, for 15 minutes).
export function UndoMovementToast() {
  const { flash } = usePage<{ flash: Flash }>().props
  const movementId = flash?.undo_movement

  useEffect(() => {
    if (!movementId || movementId === lastShown) return
    lastShown = movementId
    toast(t('Movement recorded'), {
      duration: 10000,
      action: {
        label: t('Undo'),
        onClick: () => router.post(`/stock_movements/${movementId}/undo`, {}, { preserveScroll: true, preserveState: true }),
      },
    })
  }, [movementId])

  return null
}
