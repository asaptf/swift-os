// SPDX-License-Identifier: Apache-2.0

type Row = Record<string, unknown>;

/** Fields that every default row has. A CMS row without one of them cannot be shown. */
function requiredFields(rows: Row[]): string[] {
	return Object.keys(rows[0]).filter((key) => rows.every((row) => row[key]));
}

/** CMS data over the defaults. Empty values keep the default. List rows that miss a
 *  required field are skipped: an older database still holds rows in an earlier shape. */
export function withDefaults<T extends object>(defaults: T, data: Partial<T> | null): T {
	const out = { ...defaults };
	for (const key of Object.keys(defaults) as (keyof T)[]) {
		let value: unknown = data?.[key];
		if (Array.isArray(defaults[key])) {
			const fields = requiredFields(defaults[key] as Row[]);
			value = Array.isArray(value) ? value.filter((row) => fields.every((f) => row?.[f])) : [];
			if ((value as Row[]).length === 0) continue;
		}
		if (value) out[key] = value as T[keyof T];
	}
	return out;
}
