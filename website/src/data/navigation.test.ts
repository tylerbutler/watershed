import assert from "node:assert/strict";
import { test } from "node:test";

import {
  activeSectionId,
  contextualNavigation,
  footerNavigationSections,
  topNavigationGroups,
} from "./navigation.ts";

test("top navigation follows the learning path and pairs the model sections", () => {
  assert.deepEqual(
    topNavigationGroups.flatMap((group) => group.links.map((link) => link.label)),
    [
      "Foundations",
      "Components",
      "Guide",
      "Field atlas",
      "Runtime",
      "Models",
      "Examples",
      "Source",
      "Search",
    ],
  );
  assert.deepEqual(
    topNavigationGroups[0]?.links.map((link) => link.label),
    ["Foundations", "Components"],
  );
});

test("footer sections preserve the top navigation learning path", () => {
  assert.deepEqual(
    footerNavigationSections.map((section) => section.label),
    ["Foundations", "Components", "Guide", "Field atlas", "Runtime"],
  );
});

test("nested sections expose their own ordered sheet index", () => {
  const navigation = contextualNavigation("/component-model/ports");

  assert.equal(navigation?.label, "Component model");
  assert.deepEqual(
    navigation?.links.map((link) => link.label),
    ["Overview", "01 Components", "02 Ports", "03 Workspaces"],
  );
  assert.equal(navigation?.links[2]?.current, true);
});

test("singleton destinations do not add an empty contextual row", () => {
  assert.equal(contextualNavigation("/models"), null);
  assert.equal(contextualNavigation("/examples"), null);
});

test("every page lights the section it belongs to", () => {
  assert.equal(activeSectionId("/"), null);
  assert.equal(activeSectionId("/structures"), "atlas");
  assert.equal(activeSectionId("/structures/maps"), "atlas");
  for (const demo of ["/text", "/sequence", "/directory", "/sudoku", "/counter-bug", "/json-ot", "/rich-text", "/mv-register"]) {
    assert.equal(activeSectionId(demo), "atlas", demo);
  }
  assert.equal(activeSectionId("/sharedtree"), "models");
  assert.equal(activeSectionId("/sharedtree/checklist"), "models");
  assert.equal(activeSectionId("/patterns"), "guide");
  assert.equal(activeSectionId("/guide/race"), "guide");
});

test("the atlas has one name everywhere", () => {
  const navigation = contextualNavigation("/text");
  assert.equal(navigation?.label, "Field atlas");
  assert.equal(navigation?.links.some((link) => link.current), false);
  const atlas = footerNavigationSections.find((section) => section.id === "atlas");
  assert.equal(atlas?.label, "Field atlas");
  assert.equal(atlas !== undefined && "footerTitle" in atlas, false, "no second name in the footer");
});
