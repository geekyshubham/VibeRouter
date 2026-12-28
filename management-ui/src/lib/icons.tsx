/* ============================================================================
   icons — inline stroke SVGs in currentColor, on a 24-unit grid with round caps
   (Lucide paths, ISC license). Two sizes only: 16 (default) and 20 (phone tab
   bar, empty states). The drawn stroke is 1.5px at both, so weights always
   match. Icons set their own size: CSS must never size an SVG.
     <Icon.Copy />   <Icon.Users size={20} />
   ========================================================================== */
import type { ReactNode, SVGProps } from 'react';

export type IconSize = 16 | 20;
export type IconProps = Omit<SVGProps<SVGSVGElement>, 'width' | 'height' | 'strokeWidth' | 'viewBox' | 'children'> & { size?: IconSize };
/** Any icon of the set, for props such as `icon` or `Glyph`. */
export type IconType = (props: IconProps) => JSX.Element;

/** A string is one path; anything else is drawn as given. */
function glyph(name: string, shape: string | ReactNode): IconType {
  const Glyph: IconType = ({ size = 16, ...rest }) => (
    <svg
      viewBox="0 0 24 24"
      width={size}
      height={size}
      fill="none"
      stroke="currentColor"
      strokeWidth={36 / size}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden
      {...rest}
    >
      {typeof shape === 'string' ? <path d={shape} /> : shape}
    </svg>
  );
  (Glyph as { displayName?: string }).displayName = `Icon.${name}`;
  return Glyph;
}

export const Icon = {
  /* ------------------------------------------------------------ Navigation */
  Gauge: glyph('Gauge', 'm12 14 4-4M3.34 19a10 10 0 1 1 17.32 0'),
  Users: glyph(
    'Users',
    <>
      <path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2" />
      <circle cx="9" cy="7" r="4" />
      <path d="M22 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75" />
    </>,
  ),
  Chart: glyph('Chart', 'M3 3v16a2 2 0 0 0 2 2h16M18 17V9M13 17V5M8 17v-3'),
  Layers: glyph(
    'Layers',
    <>
      <path d="M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83Z" />
      <path d="m22 12.65-9.17 4.16a2 2 0 0 1-1.66 0L2 12.65M22 17.65l-9.17 4.16a2 2 0 0 1-1.66 0L2 17.65" />
    </>,
  ),
  Plug: glyph('Plug', 'M12 22v-5M9 8V2M15 8V2M18 8v5a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V8Z'),
  Key: glyph(
    'Key',
    <>
      <circle cx="7.5" cy="15.5" r="5.5" />
      <path d="m21 2-9.6 9.6M15.5 7.5l3 3L22 7l-3-3" />
    </>,
  ),
  Message: glyph('Message', 'M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z'),
  Terminal: glyph('Terminal', 'm4 17 6-5-6-5M12 19h8'),
  Sliders: glyph('Sliders', 'M21 4h-7M10 4H3M21 12h-9M8 12H3M21 20h-5M12 20H3M14 2v4M8 10v4M16 18v4'),

  /* --------------------------------------------------------------- Actions */
  Plus: glyph('Plus', 'M5 12h14M12 5v14'),
  X: glyph('X', 'M18 6 6 18M6 6l12 12'),
  Check: glyph('Check', 'M20 6 9 17l-5-5'),
  Copy: glyph(
    'Copy',
    <>
      <rect width="14" height="14" x="8" y="8" rx="2" ry="2" />
      <path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2" />
    </>,
  ),
  Refresh: glyph('Refresh', 'M3 12a9 9 0 0 1 15-6.7L21 8M21 3v5h-5M21 12a9 9 0 0 1-15 6.7L3 16M3 21v-5h5'),
  Trash: glyph('Trash', 'M3 6h18M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2'),
  Pencil: glyph('Pencil', 'M17 3a2.85 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5ZM15 5l4 4'),
  More: glyph(
    'More',
    <>
      <circle cx="5" cy="12" r="1" />
      <circle cx="12" cy="12" r="1" />
      <circle cx="19" cy="12" r="1" />
    </>,
  ),
  External: glyph('External', 'M15 3h6v6M10 14 21 3M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6'),
  Upload: glyph('Upload', 'M12 3v12M17 8l-5-5-5 5M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4'),
  Download: glyph('Download', 'M12 15V3M7 10l5 5 5-5M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4'),
  Send: glyph('Send', 'm22 2-7 20-4-9-9-4ZM22 2 11 13'),
  Stop: glyph('Stop', <rect width="12" height="12" x="6" y="6" rx="2" />),
  Search: glyph(
    'Search',
    <>
      <circle cx="11" cy="11" r="8" />
      <path d="m21 21-4.3-4.3" />
    </>,
  ),
  Sort: glyph('Sort', 'm7 15 5 5 5-5M7 9l5-5 5 5'),
  ArrowUp: glyph('ArrowUp', 'M12 19V5M5 12l7-7 7 7'),
  ArrowDown: glyph('ArrowDown', 'M12 5v14M19 12l-7 7-7-7'),
  ArrowRight: glyph('ArrowRight', 'M5 12h14M12 5l7 7-7 7'),
  ChevronUp: glyph('ChevronUp', 'm18 15-6-6-6 6'),
  ChevronDown: glyph('ChevronDown', 'm6 9 6 6 6-6'),
  ChevronLeft: glyph('ChevronLeft', 'm15 18-6-6 6-6'),
  ChevronRight: glyph('ChevronRight', 'm9 18 6-6-6-6'),
  Eye: glyph(
    'Eye',
    <>
      <path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z" />
      <circle cx="12" cy="12" r="3" />
    </>,
  ),
  EyeOff: glyph(
    'EyeOff',
    'M9.9 4.24A9 9 0 0 1 12 4c7 0 10 8 10 8a13.2 13.2 0 0 1-1.67 2.68M6.61 6.61A13.5 13.5 0 0 0 2 12s3 8 10 8a9.7 9.7 0 0 0 5.39-1.61M14.12 14.12a3 3 0 1 1-4.24-4.24M2 2l20 20',
  ),
  Lock: glyph(
    'Lock',
    <>
      <rect width="18" height="11" x="3" y="11" rx="2" ry="2" />
      <path d="M7 11V7a5 5 0 0 1 10 0v4" />
    </>,
  ),

  /* ----------------------------------------------------- Notices and things */
  Alert: glyph('Alert', 'm21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3ZM12 9v4M12 17h.01'),
  Info: glyph(
    'Info',
    <>
      <circle cx="12" cy="12" r="10" />
      <path d="M12 16v-4M12 8h.01" />
    </>,
  ),
  Help: glyph(
    'Help',
    <>
      <circle cx="12" cy="12" r="10" />
      <path d="M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3M12 17h.01" />
    </>,
  ),
  Clock: glyph(
    'Clock',
    <>
      <circle cx="12" cy="12" r="10" />
      <path d="M12 6v6l4 2" />
    </>,
  ),
  WifiOff: glyph(
    'WifiOff',
    'M2 2l20 20M8.5 16.5a5 5 0 0 1 7 0M5 12.86a10 10 0 0 1 5.17-2.7M19 12.86a10 10 0 0 0-3.3-2.28M2 8.82a15 15 0 0 1 4.17-2.65M22 8.82a15 15 0 0 0-11.6-3.44M12 20h.01',
  ),
  Doc: glyph('Doc', 'M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8ZM14 2v6h6M16 13H8M16 17H8M10 9H8'),
  Globe: glyph(
    'Globe',
    <>
      <circle cx="12" cy="12" r="10" />
      <path d="M2 12h20M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10Z" />
    </>,
  ),
  Sun: glyph(
    'Sun',
    <>
      <circle cx="12" cy="12" r="4" />
      <path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41" />
    </>,
  ),
  Moon: glyph('Moon', 'M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z'),
  Monitor: glyph(
    'Monitor',
    <>
      <rect width="20" height="14" x="2" y="3" rx="2" />
      <path d="M8 21h8M12 17v4" />
    </>,
  ),
};

export default Icon;
