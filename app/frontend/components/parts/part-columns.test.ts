import { describe, expect, it } from 'vitest'

import { hiddenColumnsFrom } from './part-columns'

describe('hiddenColumnsFrom', () => {
  it('keeps known column ids only', () => {
    expect(hiddenColumnsFrom('["ipn","nope","stock_value"]')).toEqual(['ipn', 'stock_value'])
  })

  it('ignores what is not a list of ids', () => {
    expect(hiddenColumnsFrom('not json')).toEqual([])
    expect(hiddenColumnsFrom('{"ipn":true}')).toEqual([])
    expect(hiddenColumnsFrom('[1,null]')).toEqual([])
  })
})
