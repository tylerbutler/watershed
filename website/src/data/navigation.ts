import { componentModelDocs, foundationsDocs } from "./foundations.ts";
import { steps } from "./guide.ts";
import { runtimeDocs } from "./runtime.ts";
import { categories } from "./structures.ts";

export interface NavigationLink {
  label: string;
  href: string;
  footerLabel?: string;
  external?: boolean;
}

export interface NavigationSection extends NavigationLink {
  id: string;
  match: string;
  /** Pages outside `match` that belong to this section, such as live demos. */
  alsoMatch?: readonly string[];
  fullLabel?: string;
  footerTitle?: string;
  footerHubLabel?: string;
  links?: NavigationLink[];
}

export interface NavigationGroup {
  id: string;
  links: NavigationSection[];
}

const numberedLinks = (
  base: string,
  docs: readonly { slug: string; title: string }[],
): NavigationLink[] =>
  docs.map((doc, index) => ({
    label: `${String(index + 1).padStart(2, "0")} ${doc.title.split(" and ")[0]}`,
    footerLabel: doc.title,
    href: `${base}/${doc.slug}`,
  }));

export const navigationSections = {
  foundations: {
    id: "foundations",
    label: "Foundations",
    footerTitle: "Foundations",
    href: "/foundations",
    match: "/foundations",
    footerHubLabel: "Overview",
    links: numberedLinks("/foundations", foundationsDocs),
  },
  components: {
    id: "components",
    label: "Components",
    fullLabel: "Component model",
    footerTitle: "Component model",
    href: "/component-model",
    match: "/component-model",
    footerHubLabel: "Overview",
    links: numberedLinks("/component-model", componentModelDocs),
  },
  guide: {
    id: "guide",
    label: "Guide",
    fullLabel: "Build guide",
    footerTitle: "Build guide",
    href: "/guide",
    match: "/guide",
    alsoMatch: ["/patterns"],
    footerHubLabel: "Overview",
    links: steps.map((step) => ({
      label: `${step.n} ${step.title}`,
      footerLabel: `${step.n} · ${step.title}`,
      href: `/guide/${step.slug}`,
    })),
  },
  atlas: {
    id: "atlas",
    label: "Field atlas",
    href: "/structures",
    match: "/structures",
    // The dedicated live demos; their breadcrumbs already lead to a family.
    alsoMatch: [
      "/counter-bug",
      "/directory",
      "/json-ot",
      "/mv-register",
      "/rich-text",
      "/sequence",
      "/sudoku",
      "/text",
    ],
    footerHubLabel: "Overview",
    links: categories.map((category) => ({
      label: category.name,
      href: `/structures/${category.slug}`,
    })),
  },
  runtime: {
    id: "runtime",
    label: "Runtime",
    footerTitle: "Runtime",
    href: "/runtime",
    match: "/runtime",
    footerHubLabel: "Behaviors",
    links: runtimeDocs.map((doc) => ({
      label: doc.title,
      href: `/runtime/${doc.slug}`,
    })),
  },
  models: {
    id: "models",
    label: "Models",
    href: "/models",
    match: "/models",
    alsoMatch: ["/sharedtree"],
  },
  examples: {
    id: "examples",
    label: "Examples",
    href: "/examples",
    match: "/examples",
  },
  source: {
    id: "source",
    label: "Source",
    href: "https://github.com/tylerbutler/watershed",
    match: "",
    external: true,
  },
  search: {
    id: "search",
    label: "Search",
    href: "/search",
    match: "/search",
  },
} as const satisfies Record<string, NavigationSection>;

export const topNavigationGroups: NavigationGroup[] = [
  {
    id: "model",
    links: [navigationSections.foundations, navigationSections.components],
  },
  { id: "guide", links: [navigationSections.guide] },
  { id: "atlas", links: [navigationSections.atlas] },
  { id: "runtime", links: [navigationSections.runtime] },
  { id: "models", links: [navigationSections.models] },
  { id: "examples", links: [navigationSections.examples] },
  { id: "source", links: [navigationSections.source] },
  { id: "search", links: [navigationSections.search] },
];

export const footerNavigationSections = [
  navigationSections.foundations,
  navigationSections.components,
  navigationSections.guide,
  navigationSections.atlas,
  navigationSections.runtime,
] as const;

const normalizePath = (path: string) =>
  path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path;

const inSection = (section: NavigationSection, path: string) =>
  [section.match, ...(section.alsoMatch ?? [])].some(
    (match) => match !== "" && (path === match || path.startsWith(`${match}/`)),
  );

/** The top-level section a page belongs to, or null for the home sheet. */
export function activeSectionId(path: string): string | null {
  const normalizedPath = normalizePath(path);
  const sections: NavigationSection[] = Object.values(navigationSections);
  return sections.find((section) => inSection(section, normalizedPath))?.id ?? null;
}

export function contextualNavigation(path: string): {
  label: string;
  href: string;
  links: (NavigationLink & { current: boolean })[];
} | null {
  const normalizedPath = normalizePath(path);
  const sections: NavigationSection[] = Object.values(navigationSections);
  const section = sections.find(
    (candidate) => candidate.links && inSection(candidate, normalizedPath),
  );

  if (!section?.links) {
    return null;
  }

  return {
    label: section.fullLabel ?? section.label,
    href: section.href,
    links: [
      {
        label: "Overview",
        href: section.href,
        current: normalizedPath === section.href,
      },
      ...section.links.map((link) => ({
        ...link,
        current: normalizedPath === link.href,
      })),
    ],
  };
}
