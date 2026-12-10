import { FormEvent } from 'react'
import { Info, LayoutGrid } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Card, CardContent, CardDescription, CardHeader, CardTitle, CardFooter } from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Switch } from '@/components/ui/switch'

import { orderSeparators } from './ipn-section'
import type { InventoryForm, OrganizationSettings } from './types'
import { t, tn } from '@/lib/i18n'

interface InventorySectionProps {
  form: InventoryForm
  organization: OrganizationSettings
  separators: string[]
}

// Organization-wide stock defaults, and modular storage.
export function InventorySection({ form, organization, separators }: InventorySectionProps) {
  const modular = form.data.organization.bags_enabled

  const submitInventory = (e: FormEvent) => {
    e.preventDefault()
    form.patch('/settings', { preserveScroll: true })
  }

  return (
    <form onSubmit={submitInventory} className="space-y-4">
      <div>
        <h2 className="text-lg font-semibold">{t('Inventory')}</h2>
        <p className="max-w-xl text-sm text-muted-foreground">
          {t('Default behavior applied across the organization\'s stock.')}
        </p>
      </div>

      <Card>
        <CardHeader>
          <CardTitle>{t('Stock defaults')}</CardTitle>
        </CardHeader>
        <CardContent className="divide-y">
          <div className="flex items-center justify-between gap-4 py-3 first:pt-0">
            <div>
              <div className="text-sm font-medium">{t('Default low-stock threshold')}</div>
              <div className="text-xs text-muted-foreground">{t('Applied to new components unless overridden.')}</div>
            </div>
            <Input
              type="number"
              min={0}
              className="w-28 text-center font-mono"
              value={form.data.organization.default_low_stock_threshold}
              onChange={(e) => form.setData('organization', {
                ...form.data.organization,
                default_low_stock_threshold: Number(e.target.value) || 0,
              })}
            />
          </div>
          <div className="flex items-center justify-between gap-4 py-3">
            <div>
              <div className="text-sm font-medium">{t('Allow negative stock')}</div>
              <div className="text-xs text-muted-foreground">{t('Permit stock movements that exceed the available quantity.')}</div>
            </div>
            <Switch
              checked={form.data.organization.allow_negative_stock}
              onCheckedChange={(checked) => form.setData('organization', { ...form.data.organization, allow_negative_stock: checked })}
            />
          </div>
          <div className="flex items-center justify-between gap-4 py-3">
            <div>
              <div className="text-sm font-medium">{t('Reserve stock for projects')}</div>
              <div className="text-xs text-muted-foreground">{t('Confirmed projects hold their BOM quantities until built, so other projects only count what\'s left.')}</div>
            </div>
            <Switch
              checked={form.data.organization.stock_reservations_enabled}
              onCheckedChange={(checked) => form.setData('organization', { ...form.data.organization, stock_reservations_enabled: checked })}
            />
          </div>
          <div className="flex items-center justify-between gap-4 py-3 last:pb-0">
            <div>
              <div className="text-sm font-medium">{t('Default loan duration (days)')}</div>
              <div className="text-xs text-muted-foreground">{t('Suggested due date for new loans; it can be changed on each loan.')}</div>
            </div>
            <Input
              type="number"
              min={1}
              max={3650}
              className="w-28 text-center font-mono"
              value={form.data.organization.default_loan_days}
              onChange={(e) => form.setData('organization', {
                ...form.data.organization,
                default_loan_days: Number(e.target.value) || 0,
              })}
            />
          </div>
        </CardContent>
        <CardContent className="divide-y border-t pt-4">
          <div className="flex items-center justify-between gap-4 py-3 first:pt-0">
            <div>
              <div className="text-sm font-medium">{t('Consumption period (days)')}</div>
              <div className="text-xs text-muted-foreground">{t('Stock-outs over this period give each component\'s usage rate.')}</div>
            </div>
            <Input
              type="number"
              min={14}
              max={3650}
              className="w-28 text-center font-mono"
              value={form.data.organization.consumption_window_days}
              onChange={(e) => form.setData('organization', {
                ...form.data.organization,
                consumption_window_days: Number(e.target.value) || 0,
              })}
            />
          </div>
          <div className="flex items-center justify-between gap-4 py-3 last:pb-0">
            <div>
              <div className="text-sm font-medium">{t('Days covered by a threshold')}</div>
              <div className="text-xs text-muted-foreground">{t('Suggested thresholds hold this many days of use, or the supplier lead time plus a week when longer.')}</div>
            </div>
            <Input
              type="number"
              min={1}
              max={3650}
              className="w-28 text-center font-mono"
              value={form.data.organization.threshold_cover_days}
              onChange={(e) => form.setData('organization', {
                ...form.data.organization,
                threshold_cover_days: Number(e.target.value) || 0,
              })}
            />
          </div>
        </CardContent>
        <CardFooter className="justify-end border-t">
          <Button type="submit" disabled={form.processing}>{t('Save')}</Button>
        </CardFooter>
      </Card>

      {/* Modular storage: numbered sub-locations added as stock arrives,
          one component each. Nothing to do with the IPN. */}
      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2">
            <LayoutGrid className="size-4 text-muted-foreground" />
            {t('Modular storage')}
          </CardTitle>
          <CardDescription>
            {t('A container with a code (box, drawer…) is filled with numbered locations (A-1, A-2…) added as deliveries come in, one component each. A new component takes the first free location, and a location is free again as soon as it is empty. Component references (IPN) don\'t depend on it.')}
          </CardDescription>
        </CardHeader>
        <CardContent className="divide-y">
          <div className="flex items-center justify-between gap-4 py-3 first:pt-0">
            <div>
              <div className="text-sm font-medium">{t('Use modular storage')}</div>
              <div className="text-xs text-muted-foreground">
                {organization.bags_enabled
                  ? (organization.free_bags_count === 0
                    ? t('No location is free right now.')
                    : tn('{count} location is free.', '{count} locations are free.', organization.free_bags_count))
                  : t('Add numbered locations to a coded box from Storage zones.')}
              </div>
            </div>
            <Switch
              checked={modular}
              aria-label={t('Use modular storage')}
              onCheckedChange={(checked) => form.setData('organization', { ...form.data.organization, bags_enabled: checked })}
            />
          </div>
          <div className="flex items-center justify-between gap-4 py-3 last:pb-0">
            <div>
              <div className="text-sm font-medium">{t('Separator')}</div>
              <div className="text-xs text-muted-foreground">{t('Character between the container code and the location number.')}</div>
            </div>
            <div className="flex gap-1.5">
              {orderSeparators(separators).map((sep) => {
                const active = form.data.organization.bag_separator === sep
                return (
                  <Button
                    key={sep || 'none'}
                    type="button"
                    variant={active ? 'default' : 'outline'}
                    size="sm"
                    onClick={() => form.setData('organization', { ...form.data.organization, bag_separator: sep })}
                    className={`min-w-9 border px-2.5 font-mono font-semibold shadow-none ${active ? 'border-transparent' : 'text-muted-foreground'}`}
                  >
                    {sep === '' ? t('None') : sep}
                  </Button>
                )
              })}
            </div>
          </div>
        </CardContent>
        <CardFooter className="justify-end border-t">
          <Button type="submit" disabled={form.processing}>{t('Save')}</Button>
        </CardFooter>
      </Card>
      <div className="flex items-center gap-2 text-xs text-muted-foreground">
        <Info className="size-3.5 shrink-0" />
        {t('Per-component thresholds set on individual parts always take priority over this default.')}
      </div>
    </form>
  )
}
