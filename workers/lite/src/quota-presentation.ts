export const quotaPresentationKeys = ["displayName", "durationSeconds"] as const;

export function validQuotaPresentation(value: Record<string, unknown>): boolean {
  const { displayName, durationSeconds } = value;
  return (displayName === undefined || displayName === null
      || typeof displayName === "string" && /^[^\p{Cc}]{1,160}$/u.test(displayName) && displayName.trim().length > 0)
    && (durationSeconds === undefined || durationSeconds === null
      || typeof durationSeconds === "number" && Number.isInteger(durationSeconds) && durationSeconds >= 1 && durationSeconds <= 31_622_400);
}
