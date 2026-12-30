import js from "@eslint/js";
import globals from "globals";

export default [
    {
        ignores: ["zig-out/**", "zig-cache/**", "node_modules/**", "**/*.min.mjs"],
    },
    js.configs.recommended,
    {
        files: [
            "src/app/functions/templates/**/*.js",
            "functions/examples/**/*.{js,mjs}",
            "sdk/js/{src,test}/*.{js,mjs}",
            "game/**/*.js",
        ],
        languageOptions: {
            ecmaVersion: "latest",
            sourceType: "module",
            globals: {
                ...globals.browser,
                ...globals.node,
                Bun: "readonly",
            },
        },
    },
];
