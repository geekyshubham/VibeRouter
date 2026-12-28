/* Skeleton — quiet bars in the shape of what is loading. Only for the first
   load: a refetch keeps what is on screen. It appears after 200ms, so a fast
   answer shows no flicker.
     shape  'row'    tile, two lines, a figure (lists, accounts)
            'table'  one line per row
            'chart'  columns
            'text'   a title and lines */
interface Props {
  rows?: number;
  shape?: 'row' | 'table' | 'chart' | 'text';
  /** Height of one row, to match the content. */
  height?: number;
}

const COLUMNS = [38, 62, 50, 74, 30, 46, 88, 66, 54, 80, 42, 60];

export default function Skeleton({ rows = 3, shape = 'row', height }: Props) {
  if (shape === 'chart') {
    return (
      <div className="skel skel-chart" style={{ height: height ?? 160 }} aria-busy="true" aria-label="Loading" role="status">
        {COLUMNS.map((h, i) => (
          <i key={i} style={{ height: `${h}%` }} />
        ))}
      </div>
    );
  }
  return (
    <div className={`skel ${shape === 'text' ? 'plain' : ''}`} aria-busy="true" aria-label="Loading" role="status">
      {Array.from({ length: rows }, (_, i) => (
        <div key={i} className="skel-row" style={{ height: height ?? (shape === 'row' ? 60 : shape === 'table' ? 44 : 28) }}>
          {shape === 'row' && <i className="skel-tile" />}
          <span>
            <i style={{ width: `${[46, 34, 58, 40][i % 4]}%` }} />
            {shape === 'row' && <i className="thin" style={{ width: `${[26, 20, 30, 18][i % 4]}%` }} />}
          </span>
          {shape !== 'text' && <i className="skel-end" />}
        </div>
      ))}
    </div>
  );
}
