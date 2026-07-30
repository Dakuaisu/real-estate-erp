import { dirname } from "path";
import { fileURLToPath } from "url";
import { FlatCompat } from "@eslint/eslintrc";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);

const compat = new FlatCompat({
  baseDirectory: __dirname,
});

const eslintConfig = [
  ...compat.extends("next/core-web-vitals", "next/typescript"),
  {
    ignores: [
      "node_modules/**",
      ".next/**",
      "out/**",
      "build/**",
      "next-env.d.ts",
      // Written by the Supabase CLI on `supabase start`. `.temp` contains a
      // bundled, minified edge-runtime index.ts which is not ours to lint and
      // which otherwise buries real findings under ~200 generated-code errors.
      "supabase/.temp/**",
      "supabase/.branches/**",
      "supabase/snippets/**",
      "supabase/functions/**",
    ],
  },
];

export default eslintConfig;
