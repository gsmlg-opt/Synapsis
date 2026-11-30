import { createElement, memo, useRef, useState } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import {
  DataGrid,
  type DataGridColumn,
  type DataGridProps,
  type SelectionState
} from '@duskmoon-dev/components/data-grid'
import type { LiveViewHookContext } from 'duskmoon_phoenix/hooks'

type Cell = { markup: string; text: string }
type Row = { id: string; cells: Record<string, Cell> }
type GridHook = LiveViewHookContext & { root: Root }

const emptySelection: SelectionState = { rowIds: [] }

function SelectableGrid(props: DataGridProps<Row>) {
  const [selection, setSelection] = useState(emptySelection)
  const page = useRef({ pageIndex: 0, pageSize: props.defaultQuery?.pageSize })

  return createElement(DataGrid<Row>, {
    ...props,
    selection,
    onQueryChange: (query) => {
      const { pageIndex, pageSize } = query
      const previous = page.current
      page.current = { pageIndex, pageSize }

      const pageChanged = pageIndex !== previous.pageIndex || pageSize !== previous.pageSize
      if (pageChanged && selection.rowIds.length > 0) {
        setSelection(emptySelection)
        props.onSelectionChange?.(emptySelection, [])
      }
    },
    onSelectionChange: (next, rows) => {
      setSelection(next)
      props.onSelectionChange?.(next, rows)
    }
  })
}

const GridCell = memo(function GridCell({
  markup,
  className
}: {
  markup: string
  className?: string
}) {
  return createElement('div', {
    className,
    // Phoenix escapes the slot content before it is projected into the cell.
    dangerouslySetInnerHTML: { __html: markup }
  })
})

function cellText(markup: string) {
  const template = document.createElement('template')
  template.innerHTML = markup
  return template.content.textContent?.replace(/\s+/g, ' ').trim() ?? ''
}

function renderGrid(hook: GridHook) {
  const { el, root } = hook
  const header = el.querySelector<HTMLElement>('[data-grid-columns]')!
  const columns = Array.from(header.children, (element): DataGridColumn<Row> => {
    const {
      label = '',
      searchable,
      valueType,
      filterOptions,
      width,
      class: cellClass
    } = (element as HTMLElement).dataset
    const type = valueType === 'boolean' || valueType === 'enum' ? valueType : 'text'
    // TODO(upstream): duskmoon-dev/duskmoon-web#6
    const options: string[] = filterOptions ? JSON.parse(filterOptions) : []
    return {
      id: label,
      field: label,
      label,
      valueType: type,
      searchable: searchable === 'true',
      ...(searchable === 'true' && {
        filter:
          type === 'text'
            ? { control: type, operators: ['contains', 'eq'] }
            : {
                control: type,
                operators: ['eq'],
                options: options.map((value) => ({ label: value, value }))
              }
      }),
      ...(width && { width: Number(width) }),
      accessor: (row) =>
        type === 'boolean' ? row.cells[label]?.text === 'true' : (row.cells[label]?.text ?? ''),
      renderCell: (_, row) =>
        createElement(GridCell, {
          className: cellClass,
          markup: row.cells[label]?.markup ?? ''
        })
    }
  })

  const searchable = new Set(
    columns.filter((column) => column.searchable).map((column) => column.id)
  )
  const rows = Array.from(el.querySelectorAll<HTMLElement>('[data-grid-row]'), (row): Row => {
    const cells = Array.from(row.children, (element) => {
      const { label = '', searchValue } = (element as HTMLElement).dataset
      const markup = element.textContent?.trim() ?? ''
      const text = searchValue ?? (searchable.has(label) ? cellText(markup) : '')
      return [label, { markup, text }] as const
    })
    return { id: row.dataset.gridRow!, cells: Object.fromEntries(cells) }
  })

  const pageSize = Number(el.dataset.gridPageSize)
  const label = el.dataset.gridLabel!
  const selectionEvent = el.dataset.gridSelectionEvent
  root.render(
    createElement(selectionEvent ? SelectableGrid : DataGrid<Row>, {
      gridId: el.id,
      'aria-label': label,
      columns,
      rows,
      selectable: Boolean(selectionEvent),
      onSelectionChange: selectionEvent
        ? (_, selectedRows) =>
            hook.pushEvent(selectionEvent, { ids: selectedRows.map((row) => row.id) })
        : undefined,
      getRowId: (row) => row.id,
      defaultView: { density: 'compact' },
      defaultQuery: { pageSize },
      pageSizes: [pageSize, 50, 100],
      search: { label: `Search ${label.toLowerCase()}` }
    })
  )
}

export const SynapsisDataGrid = {
  mounted(this: GridHook) {
    this.root = createRoot(this.el.querySelector('[data-grid-mount]')!)
    renderGrid(this)
  },
  updated(this: GridHook) {
    renderGrid(this)
  },
  destroyed(this: GridHook) {
    this.root.unmount()
  }
}
