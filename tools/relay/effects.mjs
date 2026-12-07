export function performEffects(store, next, actions, onFailure, enqueue, after) {
  try {
    store.storage(actions);
  } catch (error) {
    onFailure(error);
    throw error;
  }
  store.write(next);
  enqueue(actions);
  after();
}
