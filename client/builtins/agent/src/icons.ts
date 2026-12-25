import { createElement, type SVGProps } from "react";

/** 分叉双箭头图标（遵循 Heroicons 24×24 outline 1.5px 描边规范，用于会话分叉入口与分支标识）。 */
export function ForkArrowIcon(props: SVGProps<SVGSVGElement>) {
    return createElement(
        "svg",
        {
            xmlns: "http://www.w3.org/2000/svg",
            fill: "none",
            viewBox: "0 0 24 24",
            strokeWidth: 1.5,
            stroke: "currentColor",
            "aria-hidden": "true",
            "data-slot": "icon",
            ...props,
        },
        createElement("path", {
            strokeLinecap: "round",
            strokeLinejoin: "round",
            d: "M16 3h5v5M8 3H3v5M12 21v-7.5a4 4 0 0 0-1.172-2.828L3 3m12 6 6-6",
        }),
    );
}
