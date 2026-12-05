const { check_summary_ownership, check_summary_attachment_ordering } = await import(
  "../build/dev/javascript/watershed/watershed/runtime_callbacks_test.mjs"
);
await check_summary_ownership();
await check_summary_attachment_ordering();
