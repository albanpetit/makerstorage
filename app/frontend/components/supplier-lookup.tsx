import { useEffect, useRef, useState } from 'react'
import { Search, Loader2, FileText, Image as ImageIcon } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Badge } from '@/components/ui/badge'
import { t } from '@/lib/i18n'
import { formatUnitPrice } from '@/lib/money'

// A normalized catalog match returned by POST /parts/lookup.
export interface LookupResult {
  name: string | null
  mpn: string | null
  manufacturer: string | null
  description: string | null
  value: string | null
  package_type: string | null
  tolerance: string | null
  voltage_rating: string | null
  power_rating: string | null
  unit_price: string | null
  price_breaks: { quantity: number; unit_price: string }[]
  rohs_compliant: boolean
  datasheet_url: string | null
  // What the form sends back for the server to fetch the datasheet (signed).
  datasheet_token: string | null
  image_url: string | null
  product_url: string | null
  supplier_sku: string | null
  provider: string
}

function csrfToken(): string {
  return document.querySelector('meta[name="csrf-token"]')?.getAttribute('content') ?? ''
}

interface SupplierLookupProps {
  // Seed the search box (e.g. the part's existing MPN when editing).
  defaultQuery?: string
  // Search for this part number once, without waiting for a click (the add
  // dialog opened from a scanned supplier label).
  autoQuery?: string | null
  // Called with the chosen match — the parent prefills its form from it.
  onApply: (result: LookupResult) => void
  // Whether a datasheet/image is currently queued for attachment, for the badges.
  attached?: { datasheet: boolean; image: boolean }
}

// Human-readable label for a result's source catalog.
const PROVIDER_LABELS: Record<string, string> = {
  mouser: 'Mouser',
  digikey: 'DigiKey',
  lcsc: 'LCSC',
}

function providerLabel(provider: string): string {
  return PROVIDER_LABELS[provider] ?? provider
}

// Domains used to match a catalog result's provider to one of the org's own
// Supplier records, so a lookup can pre-fill that supplier's price/SKU/URL.
const PROVIDER_DOMAINS: Record<string, string> = {
  mouser: 'mouser.com',
  digikey: 'digikey.com',
  lcsc: 'lcsc.com',
}

// Finds the supplier that corresponds to a result's provider: the explicit
// catalog_provider tag first, then website domain, then a normalized name
// contains-check as a last resort (so "Mouser Electronics" / "Digi-Key" still
// match older untagged records). Returns undefined if none fit.
export function matchProviderSupplier<
  T extends { name: string; website?: string | null; catalog_provider?: string | null },
>(suppliers: T[], provider: string): T | undefined {
  const tagged = suppliers.find((supplier) => supplier.catalog_provider === provider)
  if (tagged) return tagged

  const domain = PROVIDER_DOMAINS[provider]
  const key = provider.toLowerCase()
  return suppliers.find((supplier) => {
    if (domain && supplier.website && supplier.website.toLowerCase().includes(domain)) return true
    return supplier.name.toLowerCase().replace(/[^a-z0-9]/g, '').includes(key)
  })
}

// Search external supplier catalogs (Mouser, DigiKey, LCSC) by manufacturer part
// number and let the user pick a match. Owns the query/results state; the
// parent owns what happens to the chosen result via `onApply`.
export function SupplierLookup({ defaultQuery = '', autoQuery = null, onApply, attached }: SupplierLookupProps) {
  const [query, setQuery] = useState(defaultQuery)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [results, setResults] = useState<LookupResult[] | null>(null)

  // A lookup resolves after the parent may have re-rendered (an automatic one
  // starts on mount): always hand the result to its latest onApply.
  const onApplyRef = useRef(onApply)
  onApplyRef.current = onApply

  const apply = (result: LookupResult) => {
    onApplyRef.current(result)
    setResults(null)
    setError(null)
  }

  const autoQueried = useRef<string | null>(null)
  useEffect(() => {
    if (!autoQuery || autoQueried.current === autoQuery) return
    autoQueried.current = autoQuery
    setQuery(autoQuery)
    runLookup(autoQuery)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [autoQuery])

  const runLookup = async (value: string = query) => {
    const mpn = value.trim()
    if (!mpn) return
    setLoading(true)
    setError(null)
    setResults(null)
    try {
      const res = await fetch('/parts/lookup', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Accept: 'application/json',
          'X-CSRF-Token': csrfToken(),
        },
        credentials: 'same-origin',
        body: JSON.stringify({ mpn }),
      })
      const json = await res.json()
      if (!res.ok) {
        setError(json.error ?? t('Lookup failed.'))
        return
      }
      const found: LookupResult[] = json.results ?? []
      if (found.length === 0) {
        setError(t('No matches found for "{mpn}".', { mpn }))
      } else if (found.length === 1) {
        apply(found[0])
      } else {
        setResults(found)
      }
    } catch {
      setError(t('Could not reach the server. Please try again.'))
    } finally {
      setLoading(false)
    }
  }

  return (
    <div className="rounded-lg border border-dashed bg-muted/40 p-4">
      <Label className="text-sm font-medium">{t('Look up from supplier catalog')}</Label>
      <p className="mb-2.5 text-xs text-muted-foreground">
        {t('Enter a manufacturer part number to auto-fill details, datasheet and image.')}
      </p>
      <div className="flex gap-2">
        <Input
          placeholder={t('e.g. RC0805FR-0710KL')}
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter') {
              e.preventDefault()
              runLookup()
            }
          }}
        />
        <Button type="button" variant="secondary" onClick={() => runLookup()} disabled={loading || !query.trim()}>
          {loading ? <Loader2 className="size-4 animate-spin" /> : <Search className="size-4" />}
          {t('Fetch')}
        </Button>
      </div>

      {error && <p className="mt-2 text-sm text-destructive">{error}</p>}

      {/* Multiple matches — let the user pick one */}
      {results && results.length > 0 && (
        <div className="mt-3 space-y-2">
          <p className="text-xs font-medium text-muted-foreground">{t('{count} matches — select one:', { count: results.length })}</p>
          <div className="max-h-64 space-y-2 overflow-y-auto">
            {results.map((result, index) => (
              <Button
                key={`${result.supplier_sku ?? result.mpn}-${index}`}
                type="button"
                variant="ghost"
                onClick={() => apply(result)}
                className="flex h-auto w-full items-start justify-start gap-3 border bg-background p-2.5 text-left font-normal whitespace-normal hover:border-primary"
              >
                {result.image_url && (
                  <img
                    src={result.image_url}
                    alt=""
                    className="size-10 shrink-0 rounded border bg-white object-contain dark:bg-muted"
                    loading="lazy"
                  />
                )}
                <div className="min-w-0 flex-1">
                  <div className="flex items-center gap-2">
                    <span className="truncate text-sm font-medium">{result.mpn ?? result.name}</span>
                    {result.manufacturer && (
                      <Badge variant="secondary" className="shrink-0 text-[10px]">{result.manufacturer}</Badge>
                    )}
                    <Badge variant="outline" className="ml-auto shrink-0 text-[10px]">{providerLabel(result.provider)}</Badge>
                  </div>
                  {result.description && <p className="truncate text-xs text-muted-foreground">{result.description}</p>}
                  <div className="mt-0.5 flex flex-wrap gap-x-3 gap-y-0.5 text-[11px] text-muted-foreground">
                    {result.package_type && <span>{result.package_type}</span>}
                    {result.value && <span>{result.value}</span>}
                    {result.unit_price && <span className="font-mono">{formatUnitPrice(parseFloat(result.unit_price))}</span>}
                  </div>
                </div>
              </Button>
            ))}
          </div>
        </div>
      )}

      {/* What will be attached once a match is applied */}
      {attached && (attached.datasheet || attached.image) && (
        <div className="mt-3 flex flex-wrap gap-2">
          {attached.datasheet && (
            <Badge variant="secondary" className="gap-1">
              <FileText className="size-3" /> {t('Datasheet will be attached')}
            </Badge>
          )}
          {attached.image && (
            <Badge variant="secondary" className="gap-1">
              <ImageIcon className="size-3" /> {t('Image will be attached')}
            </Badge>
          )}
        </div>
      )}
    </div>
  )
}
