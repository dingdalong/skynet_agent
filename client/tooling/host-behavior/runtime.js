globalThis.SkynetApp = {
    initialState() {
        return { count: 0, events: [] };
    },
    reduce(state, { type, payload }) {
        if (type === "launch")
            return {
                state: { ...state, count: state.count + 1 },
                effects: [
                    {
                        id: payload.id,
                        kind: "timer.wait",
                        input: {
                            key: payload.id,
                            milliseconds: payload.milliseconds,
                        },
                    },
                ],
            };
        if (type === "$interrupted")
            return {
                state: {
                    ...state,
                    events: [
                        ...state.events,
                        ...payload.tasks.map((id) => "interrupted:" + id),
                    ],
                },
            };
        if (type === "$effect")
            return {
                state: {
                    ...state,
                    events: [...state.events, "completed:" + payload.id],
                },
            };
        return { state };
    },
};
