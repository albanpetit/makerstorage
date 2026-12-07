import { useState } from 'react'
import { Link, router } from '@inertiajs/react'
import { AlertTriangle, Check, PackageCheck, Trash2 } from 'lucide-react'

import { usePermissions } from '@/hooks/use-permissions'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { QuantityInput } from '@/components/quantity-input'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import { formatMoney } from '@/pages/orders/helpers'
import { formatUnitPrice } from '@/lib/money'

import type { Order, OrderLine } from './types'
import { t } from '@/lib/i18n'
import { formatQuantity, isDecimalUnit, parseQuantity, quantityStep } from '@/lib/quantity'

// "Drawer A ×50, Drawer B ×50" — leaf zone name and quantity per allocation.
function allocationSummary(line: OrderLine): string {
  return line.allocations
    .map((a) => `${a.storage_location_path.split(' > ').pop()} ×${formatQuantity(a.quantity)}`)
    .join(', ')
}

interface OrderLinesTableProps {
  order: Order
  onEditAllocation: (line: OrderLine) => void
}

// The order's lines. While the order is editable, quantity and price save on
// blur and the storage column opens the allocation editor.
export function OrderLinesTable({ order, onEditAllocation }: OrderLinesTableProps) {
  const { canWrite } = usePermissions()
  // Partial delivery: the line being received and the quantity typed.
  const [receiveLine, setReceiveLine] = useState<OrderLine | null>(null)
  const [receiveQuantity, setReceiveQuantity] = useState('')
  const [receiving, setReceiving] = useState(false)

  const openReceive = (line: OrderLine) => {
    setReceiveQuantity(String(line.remaining_quantity))
    setReceiveLine(line)
  }

  const submitReceive = () => {
    if (!receiveLine) return
    router.post(`/orders/${order.id}/order_lines/${receiveLine.id}/receive`, { quantity: receiveQuantity }, {
      preserveScroll: true,
      onStart: () => setReceiving(true),
      onFinish: () => setReceiving(false),
      onSuccess: () => setReceiveLine(null),
    })
  }

  const updateLine = (line: OrderLine, data: Record<string, string | number>) => {
    router.patch(`/orders/${order.id}/order_lines/${line.id}`, { order_line: data }, { preserveScroll: true })
  }

  const changeQuantity = (line: OrderLine, raw: string) => {
    const quantity = parseQuantity(raw)
    if (quantity === null || quantity <= 0 || quantity === line.quantity) return
    if (!isDecimalUnit(line.part.unit) && !Number.isInteger(quantity)) return
    updateLine(line, { quantity })
  }

  const changePrice = (line: OrderLine, raw: string) => {
    const value = raw.trim()
    const price = Number(value)
    if (value === '' || Number.isNaN(price) || price < 0 || price === line.unit_price) return
    updateLine(line, { unit_price: price })
  }

  return (
    <Card className="overflow-hidden py-0">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead>{t('Component')}</TableHead>
            <TableHead className="text-right">{t('Quantity')}</TableHead>
            <TableHead className="text-right">{t('Unit price')}</TableHead>
            <TableHead className="text-right">{t('Subtotal')}</TableHead>
            <TableHead>{t('Storage on receipt')}</TableHead>
            {canWrite && order.editable && <TableHead className="w-10" />}
          </TableRow>
        </TableHeader>
        <TableBody>
          {order.lines.length === 0 ? (
            <TableRow>
              <TableCell colSpan={canWrite && order.editable ? 6 : 5} className="py-10 text-center text-sm text-muted-foreground">
                {t('No components yet. Add one from your inventory.')}
              </TableCell>
            </TableRow>
          ) : (
            order.lines.map((line) => (
              <TableRow key={line.id}>
                <TableCell>
                  <Link href={`/parts?highlight=${line.part.id}`} className="font-medium hover:underline">
                    {line.part.reference}
                  </Link>
                  <div className="max-w-[280px] truncate text-xs text-muted-foreground">{line.part.name}</div>
                </TableCell>
                <TableCell className="text-right">
                  {canWrite && order.editable ? (
                    <Input
                      type="number"
                      min={0}
                      step={quantityStep(line.part.unit)}
                      defaultValue={line.quantity}
                      className="ml-auto h-8 w-20 text-right font-mono"
                      onBlur={(e) => changeQuantity(line, e.target.value)}
                    />
                  ) : (
                    <span className="font-mono">{formatQuantity(line.quantity, line.part.unit)}</span>
                  )}
                  {order.editable && line.received_quantity > 0 && (
                    <div className={`mt-1 text-[11px] ${line.remaining_quantity > 0 ? 'text-amber-600 dark:text-amber-400' : 'text-emerald-600 dark:text-emerald-400'}`}>
                      {line.remaining_quantity > 0
                        ? t('{received} received, {remaining} to come', { received: formatQuantity(line.received_quantity), remaining: formatQuantity(line.remaining_quantity, line.part.unit) })
                        : t('All received')}
                    </div>
                  )}
                </TableCell>
                <TableCell className="text-right">
                  {canWrite && order.editable ? (
                    <Input
                      // Remount when the server reprices the line (a quantity change moves it to another price break).
                      key={line.unit_price ?? ''}
                      type="number"
                      min={0}
                      step="0.0001"
                      defaultValue={line.unit_price ?? ''}
                      placeholder="—"
                      className="ml-auto h-8 w-24 text-right font-mono"
                      onBlur={(e) => changePrice(line, e.target.value)}
                    />
                  ) : (
                    <span className="font-mono">{line.unit_price != null ? `${formatUnitPrice(line.unit_price)} €` : '—'}</span>
                  )}
                </TableCell>
                <TableCell className="text-right font-mono">
                  {line.subtotal != null ? formatMoney(line.subtotal) : '—'}
                </TableCell>
                <TableCell>
                  {canWrite && order.editable ? (
                    <Button
                      type="button"
                      variant="ghost"
                      onClick={() => onEditAllocation(line)}
                      className="group h-auto max-w-[260px] flex-col items-start gap-1 p-0 text-left font-normal whitespace-normal hover:bg-transparent dark:hover:bg-transparent"
                    >
                      {line.allocations.length === 0 ? (
                        <span className="text-xs text-muted-foreground underline decoration-dotted group-hover:text-foreground">
                          {t('Set zones…')}
                        </span>
                      ) : (
                        <>
                          <span className="text-xs">{allocationSummary(line)}</span>
                          {line.allocated_quantity !== line.quantity && (
                            <Badge variant="outline" className="bg-amber-100 text-amber-700 dark:bg-amber-950 dark:text-amber-400">
                              <AlertTriangle className="size-3" /> {formatQuantity(line.allocated_quantity)}/{formatQuantity(line.quantity, line.part.unit)}
                            </Badge>
                          )}
                        </>
                      )}
                    </Button>
                  ) : line.allocations.length === 0 ? (
                    <span className="text-xs text-muted-foreground">—</span>
                  ) : (
                    <span className="text-xs">{allocationSummary(line)}</span>
                  )}
                </TableCell>
                {canWrite && order.editable && (
                  <TableCell className="whitespace-nowrap">
                    {line.remaining_quantity > 0 ? (
                      <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={t('Receive part of this line')}
                        title={t('Receive part of this line')}
                        onClick={() => openReceive(line)}
                      >
                        <PackageCheck className="size-4 text-muted-foreground" />
                      </Button>
                    ) : (
                      <Check className="mx-1.5 inline size-4 text-emerald-600" aria-label={t('All received')} />
                    )}
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t('Remove line')}
                      onClick={() => router.delete(`/orders/${order.id}/order_lines/${line.id}`, { preserveScroll: true })}
                    >
                      <Trash2 className="size-4 text-muted-foreground" />
                    </Button>
                  </TableCell>
                )}
              </TableRow>
            ))
          )}
        </TableBody>
      </Table>

      <Dialog open={receiveLine !== null} onOpenChange={(open) => !open && setReceiveLine(null)}>
        <DialogContent className="sm:max-w-sm">
          <DialogHeader>
            <DialogTitle>{t('Receive {reference}', { reference: receiveLine?.part.reference ?? '' })}</DialogTitle>
            <DialogDescription>
              {t('What arrived goes into stock now, into the zones set for this line (else where the part already is). The order stays open for the rest.')}
            </DialogDescription>
          </DialogHeader>
          <div className="space-y-2">
            <Label htmlFor="receive-quantity">
              {t('Quantity received (up to {remaining})', { remaining: receiveLine ? formatQuantity(receiveLine.remaining_quantity, receiveLine.part.unit) : '' })}
            </Label>
            <QuantityInput
              id="receive-quantity"
              unit={receiveLine?.part.unit}
              value={receiveQuantity}
              onValueChange={setReceiveQuantity}
              autoFocus
            />
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setReceiveLine(null)}>{t('Cancel')}</Button>
            <Button disabled={receiving || !(parseQuantity(receiveQuantity) ?? 0)} onClick={submitReceive}>
              <PackageCheck className="size-4" />
              {t('Receive')}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </Card>
  )
}
