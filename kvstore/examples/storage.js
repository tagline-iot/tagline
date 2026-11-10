(async () => {
  await collection.put("profile", { name: "Ada", active: true });
  console.log("profile", await collection.get("profile"));
  console.log("missing", await collection.get("missing"));
  console.log("scan", await collection.scan("", 10));
  console.log("deleted", await collection.delete("profile"));
  console.log("after-delete", await collection.get("profile"));
  console.log("undefined", undefined);
})();
