const { check_summary_ownership } = await import(
  "../build/dev/javascript/watershed/watershed/runtime_callbacks_test.mjs"
);
await check_summary_ownership();
