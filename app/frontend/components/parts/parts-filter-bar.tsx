import { useState } from 'react'
import { Check, ChevronDown, Columns3, SlidersHorizontal, X } from 'lucide-react'

import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Combobox, type ComboboxOption } from '@/components/ui/combobox'
import {
  DropdownMenu,
  DropdownMenuCheckboxItem,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'

import { ParameterFilterDialog } from './parameter-filter-dialog'
import { OPTIONAL_COLUMNS, setColumnVisible, useHiddenColumns } from './part-columns'
import { SORT_OPTIONS } from './part-meta'
import type { SortKey } from './types'
import type { PartFilters } from './use-part-filters'
import { t } from '@/lib/i18n'

// Which optional inventory columns are shown (kept per browser).
function ColumnsMenu() {
  const hidden = useHiddenColumns()
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button variant="outline" size="sm" className="h-8 gap-1.5 text-xs" aria-label={t('Columns')}>
          <Columns3 className="size-3.5" />
          <span className="hidden lg:inline">{t('Columns')}</span>
          {hidden.size > 0 && (
            <Badge className="h-4 min-w-4 rounded-full px-1 text-[10px]">{OPTIONAL_COLUMNS.length - hidden.size}</Badge>
          )}
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="min-w-44">
        {OPTIONAL_COLUMNS.map((column) => (
          <DropdownMenuCheckboxItem
            key={column.id}
            checked={!hidden.has(column.id)}
            onCheckedChange={(checked) => setColumnVisible(column.id, checked === true)}
            onSelect={(event) => event.preventDefault()}
            className="text-xs"
          >
            {column.label}
          </DropdownMenuCheckboxItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  )
}

interface FacetMenuProps {
  label: string
  options: { value: string; label: string; count: number }[]
  active: string[]
  onToggle: (value: string) => void
}

// One facet as a compact dropdown of checkboxes: the button shows how many of
// its values are on, so long lists (packages, suppliers) stay one button wide
// instead of rows of chips. The menu stays open while values are toggled.
function FacetMenu({ label, options, active, onToggle }: FacetMenuProps) {
  if (options.length === 0) return null

  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button
          variant="outline"
          size="sm"
          className={`h-8 gap-1.5 px-2 text-xs shadow-none ${active.length > 0 ? 'border-primary' : ''}`}
        >
          {label}
          {active.length > 0 && <Badge className="h-4 min-w-4 rounded-full px-1 text-[10px]">{active.length}</Badge>}
          <ChevronDown className="size-3.5 opacity-60" />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="start" className="max-h-80 min-w-48">
        {options.map((opt) => (
          <DropdownMenuCheckboxItem
            key={opt.value}
            checked={active.includes(opt.value)}
            onSelect={(e) => e.preventDefault()}
            onCheckedChange={() => onToggle(opt.value)}
            className="text-xs"
          >
            <span className="flex-1 truncate">{opt.label}</span>
            <span className="ml-3 text-muted-foreground tabular-nums">{opt.count}</span>
          </DropdownMenuCheckboxItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  )
}

interface PartsFilterBarProps {
  filters: PartFilters
  totalCount: number
}

// Category picker, facet menus, sort select and active-filter pills above the
// parts table. Counts come from the server (PartsIndexQuery#facets).
export function PartsFilterBar({ filters, totalCount }: PartsFilterBarProps) {
  const { filters: current, facets, setCategory, setSort, toggleFacet, setParameterFilter, activePills, clearAllFilters } = filters
  const categoryChips = facets.categories
  const categoryId = current.category
  const [parameterId, setParameterId] = useState<number | null>(null)
  const parameterFacet = facets.parameters.find((facet) => facet.id === parameterId) ?? null

  const categoryOptions: ComboboxOption[] = [
    { value: '', label: t('All categories'), selectedLabel: t('Categories'), hint: String(totalCount) },
    ...categoryChips.map((chip) => ({ value: String(chip.id), label: chip.name, hint: String(chip.count) })),
  ]

  return (
    <div className="flex shrink-0 flex-col gap-2 border-b bg-background px-4 py-2.5 sm:px-5">
      {/* One row of compact controls: category, facets, parameters, sort.
          Phones scroll it sideways rather than stacking it. */}
      <div className="-mx-4 flex items-center gap-1.5 overflow-x-auto px-4 [scrollbar-width:none] sm:mx-0 sm:flex-wrap sm:overflow-visible sm:px-0 [&>*]:shrink-0">
        {categoryChips.length > 0 && (
          <Combobox
            options={categoryOptions}
            value={categoryId == null ? '' : String(categoryId)}
            onValueChange={(value) => setCategory(value === '' ? null : Number(value))}
            searchPlaceholder={t('Search categories…')}
            className={`h-8 w-44 text-xs sm:w-40 xl:w-48 ${categoryId != null ? 'border-primary' : ''}`}
            contentClassName="min-w-64"
          />
        )}
        <FacetMenu label={t('Status')} options={facets.status} active={current.status} onToggle={(v) => toggleFacet('status', v)} />
        <FacetMenu label={t('Package')} options={facets.package} active={current.package} onToggle={(v) => toggleFacet('package', v)} />
        <FacetMenu label={t('Footprint')} options={facets.footprint} active={current.footprint} onToggle={(v) => toggleFacet('footprint', v)} />
        <FacetMenu label={t('Supplier')} options={facets.supplier} active={current.supplier} onToggle={(v) => toggleFacet('supplier', v)} />
        {facets.parameters.length > 0 && (
          <DropdownMenu>
            <DropdownMenuTrigger asChild>
              <Button
                variant="outline"
                size="sm"
                className={`h-8 gap-1.5 px-2 text-xs shadow-none ${current.parameters.length > 0 ? 'border-primary' : ''}`}
              >
                <SlidersHorizontal className="size-3.5" />
                {t('Parameters')}
                {current.parameters.length > 0 && (
                  <Badge className="h-4 min-w-4 rounded-full px-1 text-[10px]">{current.parameters.length}</Badge>
                )}
                <ChevronDown className="size-3.5 opacity-60" />
              </Button>
            </DropdownMenuTrigger>
            <DropdownMenuContent align="start" className="max-h-80 min-w-48">
              {facets.parameters.map((facet) => {
                const active = current.parameters.some((filter) => filter.id === facet.id)
                return (
                  <DropdownMenuItem key={facet.id} onSelect={() => setParameterId(facet.id)} className="text-xs">
                    <Check className={`size-3.5 ${active ? '' : 'invisible'}`} />
                    <span className="flex-1 truncate">{facet.name}</span>
                    <span className="ml-3 text-muted-foreground tabular-nums">{facet.count}</span>
                  </DropdownMenuItem>
                )
              })}
            </DropdownMenuContent>
          </DropdownMenu>
        )}
        <div className="hidden flex-1 sm:block" />
        <Select value={current.sort} onValueChange={(value) => setSort(value as SortKey)}>
          <SelectTrigger className="h-8 w-auto gap-1.5 text-xs" size="sm" aria-label={t('Sort')}>
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {SORT_OPTIONS.map((option) => (
              <SelectItem key={option.value} value={option.value}>{option.label}</SelectItem>
            ))}
          </SelectContent>
        </Select>
        <ColumnsMenu />
      </div>

      <ParameterFilterDialog
        key={parameterId ?? 'none'}
        facet={parameterFacet}
        current={current.parameters.find((filter) => filter.id === parameterId)}
        onOpenChange={(open) => !open && setParameterId(null)}
        onApply={(filter) => {
          if (parameterId != null) setParameterFilter(parameterId, filter)
          setParameterId(null)
        }}
      />

      {/* Active filter pills */}
      {activePills.length > 0 && (
        <div className="flex flex-wrap items-center gap-2">
          {activePills.map((pill) => (
            <span
              key={pill.key}
              className="inline-flex items-center gap-1 rounded-full bg-muted px-2.5 py-1 text-xs font-medium"
            >
              {pill.label}
              <Button
                variant="ghost"
                size="icon"
                onClick={pill.remove}
                aria-label={t('Remove filter {name}', { name: pill.label })}
                className="size-4 rounded-full text-muted-foreground hover:bg-transparent hover:text-foreground"
              >
                <X className="size-3" />
              </Button>
            </span>
          ))}
          <Button
            variant="link"
            size="sm"
            onClick={clearAllFilters}
            className="h-auto px-0 text-xs text-muted-foreground underline underline-offset-2 hover:text-foreground"
          >
            {t('Clear all')}
          </Button>
        </div>
      )}
    </div>
  )
}
