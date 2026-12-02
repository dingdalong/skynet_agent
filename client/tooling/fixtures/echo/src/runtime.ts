import { defineApp } from "@skynet/app-runtime";

export default defineApp({
    initialState: () => ({ count: 0 }),
    reduce: (state, command) => ({
        state:
            command.type === "increment" ? { count: state.count + 1 } : state,
    }),
});
