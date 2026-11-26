import { useState } from "react";

type Props = { title: string };

export function Panel({ title }: Props) {
  const [open, setOpen] = useState<boolean>(false);
  return <div className="panel" onClick={() => setOpen(!open)}>{title}</div>;
}
