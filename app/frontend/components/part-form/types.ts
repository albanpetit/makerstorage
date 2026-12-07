import { LookupResult } from '@/components/supplier-lookup'
import type { PriceBreak } from '@/lib/money'

export interface Category {
  id: number
  name: string
}

export interface Footprint {
  id: number
  name: string
  mounting_type: string | null
}

export interface Supplier {
  id: number
  name: string
  website?: string | null
  catalog_provider?: string | null
}

export interface Tag {
  id: number
  name: string
  color: string | null
}

// Shape of OptionListSerializers#serialize_storage_locations.
import type { StorageLocationOption } from '@/components/storage-location-select'
export type { StorageLocationOption }

// A supplier link as returned by the server (existing part-supplier row).
export interface PartSupplier {
  id: number
  supplier_id: number
  supplier_name: string
  supplier_sku: string | null
  unit_price: number | null
  lead_time_days: number | null
  url: string | null
  is_preferred: boolean
  notes: string | null
  price_breaks: PriceBreak[]
}

// A price break row being edited (both fields as typed).
export interface PendingPriceBreak {
  quantity: string
  unit_price: string
}

// A supplier row being edited in the form. Existing links carry their `id` (so
// the server updates rather than recreates); newly added ones leave it
// undefined.
export interface PendingSupplier {
  tempId: string
  id?: number
  supplier_id: string
  supplier_name: string
  supplier_sku: string
  unit_price: string
  lead_time_days: string
  url: string
  is_preferred: boolean
  notes: string
  price_breaks: PendingPriceBreak[]
}

export type NewSupplier = Omit<PendingSupplier, 'tempId' | 'id' | 'supplier_name'>

// The flat, all-strings shape the part form fields bind to.
export interface PartFormData {
  name: string
  mpn: string
  sku: string
  barcode: string
  ipn: string
  // Box & bag numbering: the chosen bag's id ('' = first free bag on add, no
  // bag on edit). Ignored by the server in the other numbering modes.
  bag_id: string
  // Box & bag numbering: a box to open a new bag in for this part, when the
  // operator picks "New bag" rather than an existing one ('' = none).
  new_bag_box_id: string
  manufacturer: string
  description: string
  value: string
  tolerance: string
  voltage_rating: string
  power_rating: string
  package_type: string
  category_id: string
  footprint_id: string
  unit_price: string
  min_stock_threshold: string
  target_stock: string
  unit: string
  pack_size: string
  status: string
  rohs_compliant: boolean
  storage_notes: string
  kicad_symbol: string
  kicad_footprint: string
  tag_ids: number[]
  // Parameter definition id => value; null = removed in this form.
  parameters: Record<string, string | null>
}

// A part's parameter value, as PartsController#serialize_part_parameters
// sends it (`display` is the canonical form, e.g. "4.7 kΩ").
export interface PartParameterValue {
  id: number
  name: string
  value: string
  display: string
}

// The full part payload fetched from GET /parts/:id/edit (JSON).
export interface FullPart {
  id: number
  name: string
  mpn: string | null
  sku: string | null
  barcode: string | null
  ipn: string | null
  bag_id: number | null
  manufacturer: string | null
  description: string | null
  value: string | null
  tolerance: string | null
  voltage_rating: string | null
  power_rating: string | null
  package_type: string | null
  status: string
  unit_price: number | null
  min_stock_threshold: number
  target_stock: number | null
  unit: string
  pack_size: number | null
  rohs_compliant: boolean
  storage_notes: string | null
  kicad_symbol: string | null
  kicad_footprint: string | null
  category_id: number
  footprint_id: number | null
  tag_ids: number[]
  part_suppliers: PartSupplier[]
  thumbnail_url: string | null
  parameters: PartParameterValue[]
}

export const EMPTY_SUPPLIER: NewSupplier = {
  supplier_id: '',
  supplier_sku: '',
  unit_price: '',
  lead_time_days: '',
  url: '',
  is_preferred: false,
  notes: '',
  price_breaks: [],
}

export const EMPTY_PART: PartFormData = {
  name: '',
  mpn: '',
  sku: '',
  barcode: '',
  ipn: '',
  bag_id: '',
  new_bag_box_id: '',
  manufacturer: '',
  description: '',
  value: '',
  tolerance: '',
  voltage_rating: '',
  power_rating: '',
  package_type: '',
  category_id: '',
  footprint_id: '',
  unit_price: '',
  min_stock_threshold: '0',
  target_stock: '',
  unit: 'piece',
  pack_size: '',
  status: 'active',
  rohs_compliant: false,
  storage_notes: '',
  kicad_symbol: '',
  kicad_footprint: '',
  tag_ids: [],
  parameters: {},
}

// Maps a fetched part into the flat, all-strings shape the form fields use.
export function toFormPart(part: FullPart): PartFormData {
  return {
    name: part.name,
    mpn: part.mpn || '',
    sku: part.sku || '',
    barcode: part.barcode || '',
    ipn: part.ipn || '',
    bag_id: part.bag_id?.toString() || '',
    new_bag_box_id: '',
    manufacturer: part.manufacturer || '',
    description: part.description || '',
    value: part.value || '',
    tolerance: part.tolerance || '',
    voltage_rating: part.voltage_rating || '',
    power_rating: part.power_rating || '',
    package_type: part.package_type || '',
    category_id: part.category_id.toString(),
    footprint_id: part.footprint_id?.toString() || '',
    unit_price: part.unit_price?.toString() || '',
    min_stock_threshold: part.min_stock_threshold.toString(),
    target_stock: part.target_stock?.toString() || '',
    unit: part.unit,
    pack_size: part.pack_size?.toString() || '',
    status: part.status,
    rohs_compliant: part.rohs_compliant,
    storage_notes: part.storage_notes || '',
    kicad_symbol: part.kicad_symbol || '',
    kicad_footprint: part.kicad_footprint || '',
    tag_ids: part.tag_ids,
    parameters: Object.fromEntries(part.parameters.map((parameter) => [String(parameter.id), parameter.value])),
  }
}

// The form's part as the server takes it: parameters go as
// `parameter_values` (definition id => value, "" removes one).
export function partPayload<T extends { parameters: Record<string, string | null> }>(part: T) {
  const { parameters, ...rest } = part
  const parameter_values = Object.fromEntries(
    Object.entries(parameters).map(([id, value]) => [id, value ?? '']),
  )
  return { ...rest, parameter_values }
}

// Turns a (possibly dotted, nested) error key into a readable label, e.g.
// 'part.min_stock_threshold' -> 'Min Stock Threshold'.
export function fieldLabel(key: string): string {
  const name = key.includes('.') ? key.split('.').pop()! : key
  return name
    .replace(/_/g, ' ')
    .replace(/([a-z])([A-Z])/g, '$1 $2')
    .replace(/\b\w/g, (char) => char.toUpperCase())
}

// The field patch to apply when a catalog lookup result is chosen. Only
// overwrites fields the result actually provides, leaving anything already
// entered intact.
export function lookupResultPatch(result: LookupResult, part: PartFormData): Partial<PartFormData> {
  return {
    name: result.name || part.name,
    mpn: result.mpn || part.mpn,
    manufacturer: result.manufacturer || part.manufacturer,
    description: result.description || part.description,
    value: result.value || part.value,
    package_type: result.package_type || part.package_type,
    tolerance: result.tolerance || part.tolerance,
    voltage_rating: result.voltage_rating || part.voltage_rating,
    power_rating: result.power_rating || part.power_rating,
    unit_price: result.unit_price || part.unit_price,
    rohs_compliant: result.rohs_compliant || part.rohs_compliant,
  }
}

// What a scanned supplier bag label tells the add-part dialog about a part
// that isn't in the inventory yet (all optional, as labels vary).
export interface AddPartPrefill {
  mpn?: string
  manufacturer?: string
  provider?: string
  supplier_sku?: string
  quantity?: string
  // A free bag scanned in the Scanner ("Create a part here").
  bag_id?: string
}

// Box & bag numbering: a bag the part form can put the part in (the free ones,
// plus the part's own). The server sends null when the org numbers parts
// another way.
export interface BagOption {
  id: number
  code: string
}

// Box & bag numbering: a box the part form can open a new bag in, with the
// code that bag will get (and so the part's IPN).
export interface BagBox {
  id: number
  name: string
  next_code: string
}
